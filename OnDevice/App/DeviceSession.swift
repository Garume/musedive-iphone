import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubLive
import DeviceHubTransport
import Combine
import UIKit
import Vision
import OSLog
import MuseLoopback

private extension PhoneConnectionState {
    var diagnostic: String {
        switch self {
        case .pairing: "pairing"
        case .chooseDevice: "chooseDevice"
        case .needsAction(let issue): "needsAction.\(issue)"
        case .idle: "idle"
        case .startingTunnel: "startingTunnel"
        case .pairingRequired: "pairingRequired"
        case .connecting: "connecting"
        case .checkingReadiness: "checkingReadiness"
        case .ready: "ready"
        case .stopping: "stopping"
        }
    }
}

/// The only owner of the native connection, frames and input conversion.
@MainActor final class DeviceSession: ObservableObject {
    @Published var state: PhoneConnectionState = .idle {
        didSet {
            if state != oldValue { trace("\(oldValue.diagnostic)->\(state.diagnostic)") }
        }
    }
    private let log = Logger(subsystem: "MuseDiveLocal", category: "Session")
    private var sequence = 0
    var audioPlaying: () -> Bool = { false }

    // Only fixed labels and numbers. Never serialize events, errors or pairing values.
    func trace(_ label: String) {
        let received = frame?.metadata.receivedAt.timeIntervalSince1970 ?? 0
        let phase = UIApplication.shared.applicationState.rawValue
        let playing = audioPlaying()
        log.notice("MDSession \(label, privacy: .public) phase=\(phase) audio=\(playing) lastFrameUnix=\(received)")
    }
    private var connection: CellUseConnection?
    private var frame: RemoteDisplayFrame?
    private var readinessLoss: Task<Void, Never>?
    var onDisconnect: (() -> Void)?
    var hasFrame: Bool { frame != nil }
    var size: LocalInput {
        let bounds = UIScreen.main.bounds
        return LocalInput(width: bounds.width, height: bounds.height)
    }

    func connect(_ deviceID: String? = nil, pair: Bool = false, preparing: Bool = false) async throws {
        await disconnect()
        try Task.checkCancellation()
        let id = Bundle.main.bundleIdentifier!
        let link = try CellUseConnection(configuration: .init(appName: "MuseDive Local",
            providerBundleIdentifier: id + ".external", pairingService: id + ".pairing"),
            nativeSessions: try .deviceHubLive(probeScreenshots: true), externalVPN: true,
            readinessTimeout: preparing ? 300 : 30)
        connection = link
        link.onFrame = { [weak self] in self?.frame = $0 }
        link.onStateChange = { [weak self] next in
            guard let self else { return }
            let wasReady = self.state.isReady
            self.state = next
            // The SDK polls every 250 ms. A late PNG can restore readiness on
            // the next callback. Block input immediately, defer only cancellation.
            let pending = self.readinessLoss != nil
            self.readinessLoss?.cancel()
            self.readinessLoss = nil
            guard !next.isReady else { return }
            self.frame = nil
            guard wasReady || pending else { return }
            guard next == .checkingReadiness else { self.onDisconnect?(); return }
            self.readinessLoss = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, !Task.isCancelled, self.state == .checkingReadiness else { return }
                self.readinessLoss = nil
                self.onDisconnect?()
            }
        }
        if pair { link.pair() } else { link.connect(deviceID: deviceID) }
    }

    func disconnect() async {
        readinessLoss?.cancel(); readinessLoss = nil
        trace("disconnect.request")
        frame = nil
        let old = connection
        connection = nil
        old?.onFrame = nil; old?.onStateChange = nil
        await old?.disconnect()
    }

    func context(grant: UUID) -> LocalContext? {
        guard state.isReady, let frame, frame.metadata.orientation == .portrait,
              (0...2).contains(Date().timeIntervalSince(frame.metadata.receivedAt)),
              UIApplication.shared.isProtectedDataAvailable else { return nil }
        return LocalContext(grant: grant, generation: frame.metadata.generation.rawValue,
                            pixelsWide: frame.image.width, pixelsHigh: frame.image.height)
    }

    private func matches(_ token: LocalContext) -> Bool { context(grant: token.grant) == token }

    private func service(_ kind: Int32, token: LocalContext, text: String = "") async throws {
        var uuid = token.generation.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        let high = bytes.prefix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
        let low = bytes.suffix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
        let ticket = Array(text.utf8).withUnsafeBufferPointer {
            md_action_start(high, low, kind, $0.baseAddress, UInt($0.count))
        }
        guard ticket != 0 else { throw LocalFailure("端末サービスを開始できませんでした") }
        let until = ContinuousClock.now + .seconds(5)
        while !Task.isCancelled, ContinuousClock.now < until {
            switch md_action_poll(ticket, 0) {
            case 1: return
            case 0: try? await Task.sleep(for: .milliseconds(30))
            case -2:
                trace("service.unavailable kind=\(kind)")
                throw LocalFailure("端末サービスを開けませんでした")
            case -3:
                trace("service.deliveryUnknown kind=\(kind)")
                throw LocalFailure("端末サービスの実行結果を確認できませんでした")
            default: throw LocalFailure("端末サービスの応答を確認できませんでした")
            }
        }
        trace("service.cancelOrTimeout kind=\(kind)")
        _ = md_action_poll(ticket, 1)
        throw LocalFailure("操作の結果が不明なため停止しました")
    }

    func emit(_ event: LocalEvent, for token: LocalContext, clipboard: Bool,
              valid: @MainActor () -> Bool = { true }) async throws {
        guard let connection, event == .input(.releaseAll) || matches(token) else { throw LocalFailure("Stale input") }
        sequence += 1
        let id = sequence
        let kind = switch event {
        case .launch: "launch"
        case .home: "home"
        case .search: "search"
        case .paste: "paste"
        default: "input"
        }
        trace("\(kind).send #\(id)")
        do {
            if case .launch(let app) = event {
                try await service(app.rawValue, token: token)
            } else if let command = event.native(for: token) {
                if case .paste(let text) = event {
                    guard clipboard else { throw LocalFailure("Clipboard disabled") }
                    try await service(3, token: token, text: text)
                    try Task.checkCancellation()
                    guard valid(), matches(token) else { throw LocalFailure("Stale paste") }
                }
                try await connection.send(command, generation: token.generation)
            } else { throw LocalFailure("Unsupported input") }
            trace("\(kind).returned #\(id)")
        } catch {
            trace("\(kind).failed #\(id) code=\((error as NSError).code)")
            throw error
        }
    }

    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext, valid: @escaping @MainActor () -> Bool) async throws -> ([LocalLabel], Data?) {
        // The old frame can expire while waiting for the first post-action
        // capture. Wait only for observation, never repeat the preceding input.
        let until = ContinuousClock.now + .seconds(4)
        while !matches(token) || (frame?.metadata.receivedAt ?? .distantPast) < (after ?? .distantPast) {
            try Task.checkCancellation()
            guard ContinuousClock.now < until, state.isReady || readinessLoss != nil,
                  UIApplication.shared.isProtectedDataAvailable else {
                throw LocalFailure("新しい画面を取得できなかったため停止しました")
            }
            if let frame {
                guard frame.metadata.generation.rawValue == token.generation,
                      frame.metadata.orientation == .portrait,
                      frame.image.width == token.pixelsWide, frame.image.height == token.pixelsHigh else {
                    throw LocalFailure("画面の向きか接続が変わったため停止しました")
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard valid(), matches(token), let frame else { throw LocalFailure("操作を停止しました") }
        let result = try await Task.detached(priority: .userInitiated) {
            let cg = frame.image
            var items: [LocalLabel] = []
            if ocr {
                let request = VNRecognizeTextRequest()
                request.recognitionLanguages = ["ja-JP", "en-US"]
                try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
                for row in request.results ?? [] {
                    guard let text = row.topCandidates(1).first?.string else { continue }
                    let box = row.boundingBox
                    items.append(LocalLabel(text: text, rect: CGRect(x: box.minX, y: 1 - box.maxY,
                                                                   width: box.width, height: box.height)))
                }
                items.sort { $0.rect.midY < $1.rect.midY }
            }
            var jpeg: Data?
            if image {
                let scale = min(1, 1280.0 / Double(max(cg.width, cg.height)))
                let bounds = CGRect(x: 0, y: 0, width: Double(cg.width) * scale, height: Double(cg.height) * scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                jpeg = UIGraphicsImageRenderer(bounds: bounds, format: format).jpegData(withCompressionQuality: 0.72) { _ in
                    UIImage(cgImage: cg).draw(in: bounds)
                }
            }
            return (items, jpeg)
        }.value
        guard valid() && matches(token), Date().timeIntervalSince(frame.metadata.receivedAt) <= 2 else {
            throw LocalFailure("Observation expired")
        }
        return result
    }
}
