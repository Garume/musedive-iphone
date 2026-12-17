import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubLive
import DeviceHubTransport
import Combine
import UIKit
import Vision

@MainActor
final class LocalSession: ObservableObject, LocalHost {
    let muse = MuseBridge()
    let recorder = VoiceRecorder()
    let window = ControlWindow()
    private lazy var controller = LocalController(self)
    private var connection: CellUseConnection?
    private var frame: RemoteDisplayFrame?
    private var grant: UUID?
    private var recording: [Int16] = []
    private var voice: Task<Void, Never>?
    private var watch: AnyCancellable?
    @Published var state: PhoneConnectionState = .idle
    @Published var clipboard = false
    @Published var listening = false
    @Published var hasNote = false
    @Published var message = ""
    @Published var busy = false
    @Published var remaining = 0

    init() {
        do {
            let id = Bundle.main.bundleIdentifier!
            let link = try CellUseConnection(configuration: .init(appName: "MuseDive Local",
                providerBundleIdentifier: id + ".external", pairingService: id + ".pairing"),
                nativeSessions: try .deviceHubLive(probeScreenshots: true), externalVPN: true)
            connection = link
            link.onFrame = { [weak self] in self?.frame = $0 }
            link.onStateChange = { [weak self] next in
                guard let self else { return }
                self.state = next
                if !next.isReady {
                    self.frame = nil
                    if self.busy { self.endGrant("画面または入力の接続が切れたため停止しました") }
                }
            }
        } catch { message = "cell-use を初期化できませんでした。ビルドを確認してください。" }
        muse.onInvoke = { [weak self] command, params in
            guard let self else { return ["ok": false, "error": "Session ended"] }
            return await self.controller.invoke(command, params)
        }
        watch = muse.$connected.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected, let self, self.busy { self.endGrant("Muse の接続が切れたため停止しました") }
        }
    }

    func connect(_ device: String? = nil) {
        connection?.connect(deviceID: device)
    }

    func pair() { connection?.pair() }

    func record() async {
        guard !listening, !busy, state == .idle else { return }
        listening = true
        defer { listening = false }
        guard await VoiceRecorder.permitted() else { message = "マイクを許可してください"; return }
        guard listening else { return }
        message = "マイクを準備しています"
        let samples = await recorder.record(onStart: {}, onReady: { [weak self] in self?.message = "話してください" })
        guard listening else { return }
        recording = samples ?? []
        hasNote = !recording.isEmpty
        message = hasNote ? "録音しました。操作を開始すると Muse に送信します。" : "音声がありません。もう一度録音してください。"
    }

    func clearNote() { recording = []; hasNote = false }

    func start() {
        guard !busy, state.isReady, muse.connected, frame != nil else { return }
        busy = true
        message = "操作時間を確保しています"
        window.begin(tick: { [weak self] seconds in
            guard let self else { return }
            self.remaining = seconds
            guard self.grant == nil else { return }
            guard self.state.isReady, self.muse.connected else { self.stop(); return }
            let id = UUID()
            self.grant = id
            self.message = "Muse からの操作を受け付けています"
            guard self.hasNote else { return }
            let note = self.recording
            self.clearNote()
            self.voice = Task { [weak self] in
                guard let self, self.grant == id else { return }
                let result = await self.muse.voiceTurn(pcm16k: note, onHeard: { [weak self] text in
                    if self?.grant == id { self?.message = text }
                }, onReply: { [weak self] text in
                    if self?.grant == id { self?.message = text }
                })
                guard self.grant == id else { return }
                switch result {
                case .failed(let reason): self.stop(reason)
                case .noReply: self.stop("Muse から返信がありませんでした")
                case .replied: break
                }
            }
        }, ended: { [weak self] reason in self?.stop(reason) })
    }

    private func endGrant(_ reason: String) {
        grant = nil
        controller.gate.expireAll()
        window.finish()
        voice?.cancel()
        voice = nil
        busy = false
        remaining = 0
        message = reason
    }

    func stop(_ reason: String = "停止しました") {
        endGrant(reason)
        listening = false
        recorder.stop()
        clearNote()
        frame = nil
        muse.disconnect()
        state = .stopping
        Task { [weak self] in
            guard let self else { return }
            await self.connection?.disconnect()
            self.state = .idle
        }
    }

    var size: LocalInput {
        let bounds = UIScreen.main.bounds
        return LocalInput(width: bounds.width, height: bounds.height)
    }

    var context: LocalContext? {
        guard let grant, window.active, muse.connected, state.isReady, let frame,
              frame.metadata.orientation == .portrait,
              (0...2).contains(Date().timeIntervalSince(frame.metadata.receivedAt)) else { return nil }
        return LocalContext(grant: grant, generation: frame.metadata.generation.rawValue,
                            pixelsWide: frame.image.width, pixelsHigh: frame.image.height)
    }

    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        guard let connection, event == .input(.releaseAll) || context == token else { throw LocalFailure("Stale input") }
        if case .paste(let text) = event {
            guard clipboard else { throw LocalFailure("Clipboard disabled") }
            let board = UIPasteboard.general
            board.setItems([["public.utf8-plain-text": text]],
                           options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)])
            guard board.string == text else { throw LocalFailure("Clipboard write unconfirmed") }
        }
        let command = event.native(for: token)
        try await connection.send(command, generation: token.generation)
    }

    func upload(_ data: Data, path: String) async -> Bool {
        await muse.uploadFile(path: path, data: data)
    }

    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext) async throws -> ([LocalLabel], Data?) {
        let until = ContinuousClock.now + .seconds(2)
        while let after, let frame, frame.metadata.receivedAt < after, ContinuousClock.now < until {
            guard context == token else { throw LocalFailure("Screen changed") }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard context == token, let frame, frame.metadata.receivedAt >= (after ?? .distantPast) else {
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
                let scale = min(1, 768.0 / Double(max(cg.width, cg.height)))
                let bounds = CGRect(x: 0, y: 0, width: Double(cg.width) * scale, height: Double(cg.height) * scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                jpeg = UIGraphicsImageRenderer(bounds: bounds, format: format).jpegData(withCompressionQuality: 0.62) { _ in
                    UIImage(cgImage: cg).draw(in: bounds)
                }
            }
            return (items, jpeg)
        }.value
        guard context == token, Date().timeIntervalSince(frame.metadata.receivedAt) <= 2 else {
            throw LocalFailure("Observation expired")
        }
        return result
    }
}
