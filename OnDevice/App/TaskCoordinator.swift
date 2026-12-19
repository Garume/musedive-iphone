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
final class TaskCoordinator: ObservableObject, LocalHost {
    let muse = MuseBridge()
    let recorder = VoiceRecorder()
    let window = ExecutionLease()
    let chatGPT = ChatGPTAuth()
    let setup = SetupCoordinator()
    var loopback: LocalLoopback { setup.loopback }
    var device: DeviceSession { setup.device }
    private lazy var controller = LocalController(self)
    private var grant: UUID?
    private let approvals = ApprovalGate()
    private var history: RunHistory?
    @Published private(set) var approval: ApprovalRequest?
    @Published private(set) var records: [RunRecord] = []
    @Published private(set) var completedActions = 0
    private var lockWatch: AnyCancellable?
    var expiration: Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return SigningProfile.expiration(in: data)
    }
    private var recording: [Int16] = []
    private var voice: Task<Void, Never>?
    private var watch: AnyCancellable?
    private var directTask: Task<Void, Never>?
    private var preparing: UUID?
    private var runKey = ""
    private var setupWatch: AnyCancellable?
    @Published private(set) var provider: Provider = .openAI
    @Published var model = Provider.openAI.preset
    @Published var apiKey = ""
    @Published var goal = ""
    @Published var driving = false

    var canStart: Bool { startBlockReason == nil }

    /// The same conditions control the button and its visible explanation.
    var startBlockReason: String? {
        guard history != nil else { return "履歴を保存できません。アプリを開き直してください。" }
        guard state.isReady else { return "iPhone との接続を準備してください。" }
        guard !busy else { return "現在の依頼が終わるまでお待ちください。" }
        guard !listening else { return "録音を終えてから依頼を開始してください。" }
        guard !setup.developer.downloading else { return "開発者用ファイルの取得が終わるまでお待ちください。" }
        if provider == .muse { return muse.connected ? nil : "設定で Muse に接続してください。" }
        if provider == .openAI {
            if chatGPT.working { return "ChatGPT への接続を確認しています。" }
            if chatGPT.account?.tokens == nil { return "設定で ChatGPT にログインしてください。" }
            if !chatGPT.ready { return "ChatGPT のモデル一覧を更新してください。" }
        } else if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "設定でモデル名と API キーを入力してください。"
        }
        return goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "依頼する内容を入力してください。" : nil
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

    var state: PhoneConnectionState { device.state }
    @Published var clipboard = false
    @Published var listening = false
    @Published var hasNote = false
    @Published var message = ""
    @Published var busy = false
    @Published var remaining = 0

    init() {
        do {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            history = try RunHistory(url: directory.appendingPathComponent("runs.json"))
            records = history?.records ?? []
        } catch { message = "履歴を保存できないため、操作は開始できません。" }
        lockWatch = NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)
            .sink { [weak self] _ in self?.stop("画面がロックされたため停止しました", result: .interrupted) }

        device.onDisconnect = { [weak self] in
            guard let self, self.busy else { return }
            self.stop("画面または入力の接続が切れたため停止しました", result: .interrupted)
        }
        setupWatch = setup.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        muse.onInvoke = { [weak self] command, params in
            guard let self, self.provider == .muse else { return ["ok": false, "error": "Muse inactive"] }
            return await self.controller.invoke(command, params)
        }
        watch = muse.$connected.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected, let self, self.provider == .muse, self.busy { self.stop("Muse の接続が切れたため停止しました", result: .interrupted) }
        }
    }

    func connect(_ deviceID: String? = nil) {
        guard !busy, !listening else { return }
        message = ""
        setup.connect(deviceID)
    }
    func pair() { guard !busy, !listening else { return }; setup.connect(pair: true) }

    func backgrounded() {
        guard !busy, !listening else { return }
        // The native pairing flow holds a system background lease for the visit to Settings.
        if case .pairing = state { return }
        if state == .idle { loopback.stop() }
        else { stop("操作開始前に別のアプリへ切り替えたため、接続を停止しました。戻ったら再接続し、依頼を開始するまでこのアプリを開いておいてください。") }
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
        guard canStart else { return }
        guard device.hasFrame else {
            message = "iPhone の画面を受信するまで少し待ってから、もう一度開始してください。"
            return
        }
        do {
            try history?.start(provider: provider.rawValue, model: provider == .openAI ? chatGPT.model : model)
            records = history?.records ?? []
        } catch { message = "履歴を保存できないため開始しませんでした"; return }
        completedActions = 0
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
            self.waitForMuseApp(id)
            self.message = "操作対象のアプリに切り替えてください。切り替え後に Muse の指示を受け付けます。"
            guard self.hasNote else { return }
            let note = self.recording
            self.clearNote()
            self.voice = Task { [weak self] in
                guard let self, self.grant == id else { return }
                while !self.driving && self.grant == id {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                }
                guard self.grant == id else { return }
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
        }, ended: { [weak self] reason in self?.stop(reason, result: .interrupted) })
    }

    private func waitForMuseApp(_ id: UUID) {
        directTask = Task { [weak self] in
            do {
                while UIApplication.shared.applicationState != .background { try await Task.sleep(for: .milliseconds(150)) }
                try await Task.sleep(for: .seconds(2))
                guard let self, self.grant == id else { return }
                self.driving = true
                self.message = "Muse の指示を受け付けています"
            } catch {}
        }
    }

    func foregrounded() {
        guard busy, driving else { return }
        if approval != nil { driving = false }
        else { stop("アプリに戻ったため停止しました。履歴から結果を確認できます。", result: .partial) }
    }

    func approve(_ allowed: Bool) {
        guard let approval else { return }
        approvals.resolve(id: approval.id, allowed: allowed)
    }

    func authorize(_ intent: ActionIntent, for token: LocalContext) async throws {
        guard context == token else { throw LocalFailure("操作が停止しています") }
        let (labels, image) = try await read(after: nil, image: true, ocr: true, for: token)
        guard let prompt = ActionPolicy.review(intent, labels: labels) else { return }
        guard let image else { throw LocalFailure("確認用の画像を取得できません") }
        let request = ApprovalRequest(message: prompt, image: image, intent: intent)
        approval = request
        message = "確認が必要です。MuseDive に戻って操作内容を確認してください。"
        window.report(completed: completedActions, subtitle: "MuseDive に戻って操作を確認してください")
        let allowed = await approvals.wait(id: request.id)
        guard allowed, grant == token.grant, window.active, !Task.isCancelled else {
            approval = nil
            throw UserHandoff("操作が許可されなかったため停止しました")
        }
        message = "対象アプリに戻ってください。画面を確認してから一回だけ実行します。"
        while UIApplication.shared.applicationState != .background {
            guard grant == token.grant, window.active else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(150))
        }
        try await Task.sleep(for: .seconds(2))
        guard grant == token.grant, window.active else { throw CancellationError() }
        driving = true
        let (_, current) = try await read(after: Date(), image: true, ocr: false, for: token)
        approval = nil
        // Exact image match is deliberately conservative. Approval is not reusable on another screen.
        guard current == image else { throw UserHandoff("承認前と画面が変わったため実行しませんでした。もう一度依頼してください。") }
    }

    func inputUncertain(for token: LocalContext) {
        guard grant == token.grant else { return }
        stop("操作が途中で止まりました。画面を確認してから新しく依頼してください。", result: .interrupted) }

    func beforeInput(_ intent: ActionIntent) throws -> UUID {
        guard busy, let history else { throw LocalFailure("操作が停止しています") }
        return try history.beforeInput(kind: intent.kind)
    }

    func afterInput(_ id: UUID, outcome: ActionOutcome) throws {
        try history?.afterInput(id, outcome: outcome)
        records = history?.records ?? []
        completedActions = history?.records.first?.actions.filter { $0.outcome == .sentUnverified || $0.outcome == .verified }.count ?? 0
        window.report(completed: completedActions, subtitle: "操作の結果を確認中")
    }

    func clearHistory() {
        do { try history?.clear(); records = history?.records ?? [] }
        catch { message = "停止してから履歴を消してください" }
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
                if self.grant == id {
                    let unverified = self.history?.records.first?.actions.contains { $0.outcome != .verified } ?? false
                    self.stop(result, result: unverified ? .partial : .completed)
                }
            } catch {
                if self.grant == id {
                    self.stop((error as? UserHandoff)?.message ?? (error as? LocalFailure)?.message ?? "AI との通信または応答の確認に失敗しました",
                              result: error is UserHandoff ? .needsUser : .failed)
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

    private func endGrant(_ reason: String, result: TaskResult = .cancelled) {
        preparing = nil
        runKey = ""
        grant = nil
        directTask?.cancel()
        directTask = nil
        driving = false
        controller.gate.expireAll()
        approvals.cancel()
        approval = nil
        window.finish(success: result == .completed)
        var finalMessage = reason
        do { try history?.finish(result) } catch { finalMessage += "（終了結果を保存できませんでした）" }
        records = history?.records ?? []
        voice?.cancel()
        voice = nil
        busy = false
        remaining = 0
        message = finalMessage
    }

    func stop(_ reason: String = "停止しました", result: TaskResult = .cancelled) {
        endGrant(reason, result: result)
        listening = false
        recorder.stop()
        clearNote()
        muse.disconnect()
        setup.stop(reason)
    }

    var size: LocalInput { device.size }
    var context: LocalContext? {
        guard let grant, window.active, driving, UIApplication.shared.applicationState == .background,
              provider != .muse || muse.connected else { return nil }
        return device.context(grant: grant)
    }

    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        guard event == .input(.releaseAll) || context == token else { throw LocalFailure("Stale input") }
        try await device.emit(event, for: token, clipboard: clipboard)
    }

    func upload(_ data: Data, path: String) async -> Bool {
        guard provider == .muse else { return false }
        return await muse.uploadFile(path: path, data: data)
    }

    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext) async throws -> ([LocalLabel], Data?) {
        try await device.read(after: after, image: image, ocr: ocr, for: token, valid: { [weak self] in self?.context == token })
    }
}
