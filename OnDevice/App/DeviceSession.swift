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
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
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

    func emit(_ event: LocalEvent, for token: LocalContext, clipboard: Bool) async throws {
        guard let connection, event == .input(.releaseAll) || matches(token) else { throw LocalFailure("Stale input") }
        if case .paste(let text) = event {
            guard clipboard else { throw LocalFailure("Clipboard disabled") }
            let board = UIPasteboard.general
            board.setItems([["public.utf8-plain-text": text]],
                           options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)])
            guard board.string == text else { throw LocalFailure("Clipboard write unconfirmed") }
        }
        let command = event.native(for: token)
        sequence += 1
        let id = sequence
        let kind = switch event {
        case .home: "home"
        case .search: "search"
        case .paste: "paste"
        default: "input"
        }
        trace("\(kind).send #\(id)")
        do {
            try await connection.send(command, generation: token.generation)
            trace("\(kind).returned #\(id)")
        } catch {
            trace("\(kind).failed #\(id) code=\((error as NSError).code)")
            throw error
        }
    }

    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext, valid: @escaping @MainActor () -> Bool) async throws -> ([LocalLabel], Data?) {
        let until = ContinuousClock.now + .seconds(2)
        while let after, let frame, frame.metadata.receivedAt < after, ContinuousClock.now < until {
            guard valid() && matches(token) else { throw LocalFailure("Screen changed") }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard valid() && matches(token), let frame, frame.metadata.receivedAt >= (after ?? .distantPast) else {
            throw LocalFailure("No fresh frame")
        }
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
