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
    let chatGPT = ChatGPTAuth()
    let loopback = LocalLoopback()
    private lazy var controller = LocalController(self)
    private var connection: CellUseConnection?
    private var frame: RemoteDisplayFrame?
    private var grant: UUID?
    private var recording: [Int16] = []
    private var voice: Task<Void, Never>?
    private var watch: AnyCancellable?
    private var directTask: Task<Void, Never>?
    private var preparing: UUID?
    private var runKey = ""
    private var setupTask: Task<Void, Never>?
    private var setupID = UUID()
    @Published private(set) var provider: Provider = .openAI
    @Published var model = Provider.openAI.preset
    @Published var apiKey = ""
    @Published var goal = ""
    @Published var driving = false

    var canStart: Bool {
        guard state.isReady, !busy, !listening else { return false }
        if provider == .muse { return muse.connected }
        let authorized = provider == .openAI ? chatGPT.ready :
            (!model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
             !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return authorized && !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func select(_ next: Provider) {
        guard !busy, !listening, next != provider else { return }
        muse.disconnect()
        clearNote()
        apiKey = ""
        goal = ""
        message = ""
        provider = next
        model = next.preset
    }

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
            guard let self, self.provider == .muse else { return ["ok": false, "error": "Muse inactive"] }
            return await self.controller.invoke(command, params)
        }
        watch = muse.$connected.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected, let self, self.provider == .muse, self.busy { self.endGrant("Muse の接続が切れたため停止しました") }
        }
    }

    func connect(_ device: String? = nil) {
        prepareConnection { [weak self] in self?.connection?.connect(deviceID: device) }
    }

    func pair() { prepareConnection { [weak self] in self?.connection?.pair() } }

    private func prepareConnection(_ action: @escaping @MainActor () -> Void) {
        guard !busy, !listening, state != .stopping, !loopback.checking else { return }
        setupTask?.cancel()
        let id = UUID()
        setupID = id
        state = .startingTunnel
        setupTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.setupID == id else { return }
            let connected = await self.loopback.check()
            guard !Task.isCancelled, self.setupID == id else { return }
            if connected { action() }
            else { self.state = .needsAction(.tunnel) }
        }
    }

    func backgrounded() {
        guard !busy, !listening else { return }
        // The native pairing flow holds a system background lease for the visit to Settings.
        if case .pairing = state { return }
        if state == .idle { loopback.stop() }
        else { stop() }
    }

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

    func start() async {
        guard canStart, frame != nil else { return }
        busy = true
        let preparation = UUID()
        preparing = preparation
        if provider == .openAI {
            message = "ChatGPT のログインを確認しています"
            do {
                let key = try await chatGPT.accessToken()
                guard preparing == preparation else { return }
                runKey = key
            } catch {
                if preparing == preparation { stop((error as? LocalFailure)?.message ?? "ChatGPT にログインしてください。") }
                return
            }
        }
        guard preparing == preparation, state.isReady else { stop(); return }
        message = "操作時間を確保しています"
        window.begin(tick: { [weak self] seconds in
            guard let self else { return }
            self.remaining = seconds
            guard self.grant == nil else { return }
            guard self.state.isReady, self.provider != .muse || self.muse.connected else { self.stop(); return }
            let id = UUID()
            self.grant = id
            if self.provider != .muse {
                self.startDirect(id)
                return
            }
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

    private func startDirect(_ id: UUID) {
        let client = DirectClient(provider: provider,
            model: provider == .openAI ? chatGPT.model : model.trimmingCharacters(in: .whitespacesAndNewlines),
            key: provider == .openAI ? runKey : apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        let taskGoal = goal
        message = "操作したいアプリに切り替えてください。切り替えてから2秒後に始めます。"
        directTask = Task { [weak self] in
            guard let self, self.grant == id else { return }
            do {
                // Keep the configuration screen, task switcher and API key out of provider images.
                while UIApplication.shared.applicationState != .background {
                    try await Task.sleep(for: .milliseconds(150))
                }
                guard self.grant == id else { return }
                self.driving = true
                try await Task.sleep(for: .seconds(2))
                guard self.grant == id, let token = self.context else { throw LocalFailure("接続を確認してください") }
                let first = Date()
                var firstFrame = true
                @MainActor func capture() async throws -> Data {
                    guard self.context == token else { throw LocalFailure("操作を停止しました") }
                    let (_, jpeg) = try await self.read(after: firstFrame ? first : nil, image: true, ocr: false, for: token)
                    firstFrame = false
                    guard self.context == token, let jpeg else { throw LocalFailure("画面を取得できませんでした") }
                    return jpeg
                }
                let result = try await DirectAgent.run(goal: taskGoal, size: self.size, capture: capture,
                    decide: { goal, steps, jpeg in
                        guard self.context == token else { throw CancellationError() }
                        return try await client.next(goal: goal, history: steps, jpeg: jpeg)
                    }, unchanged: { image in
                        let current = try await capture()
                        return Self.similar(image, current)
                    }, invoke: { command, params in
                        guard self.context == token else { return ["ok":false] }
                        return await self.controller.invoke(command, params)
                    })
                if self.grant == id { self.stop(result) }
            } catch {
                if self.grant == id {
                    self.stop((error as? LocalFailure)?.message ?? "AI との通信または応答の確認に失敗しました")
                }
            }
        }
    }

    /// A coarse change detector, not a guarantee that a specific target stayed put.
    private static func similar(_ a: Data, _ b: Data) -> Bool {
        if a == b { return true }
        func sample(_ data: Data) -> [UInt8]? {
            guard let cg = UIImage(data: data)?.cgImage else { return nil }
            var pixels = [UInt8](repeating: 0, count: 48 * 96)
            let rendered = pixels.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: 48, height: 96, bitsPerComponent: 8,
                    bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 48, height: 96))
                return true
            }
            return rendered ? pixels : nil
        }
        guard let x = sample(a), let y = sample(b) else { return false }
        return zip(x,y).filter { abs(Int($0.0) - Int($0.1)) > 22 }.count < x.count / 50
    }

    private func endGrant(_ reason: String) {
        preparing = nil
        runKey = ""
        grant = nil
        directTask?.cancel()
        directTask = nil
        driving = false
        controller.gate.expireAll()
        window.finish()
        voice?.cancel()
        voice = nil
        busy = false
        remaining = 0
        message = reason
    }

    func stop(_ reason: String = "停止しました") {
        setupTask?.cancel(); setupTask = nil
        loopback.cancelCheck()
        let id = UUID()
        setupID = id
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
            guard self.setupID == id else { return }
            self.loopback.stop()
            self.state = .idle
        }
    }

    var size: LocalInput {
        let bounds = UIScreen.main.bounds
        return LocalInput(width: bounds.width, height: bounds.height)
    }

    var context: LocalContext? {
        guard let grant, window.active, state.isReady, let frame,
              provider == .muse ? muse.connected : (driving && UIApplication.shared.applicationState == .background),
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
        guard provider == .muse else { return false }
        return await muse.uploadFile(path: path, data: data)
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
