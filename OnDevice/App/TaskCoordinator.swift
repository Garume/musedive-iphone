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
    static let shared = TaskCoordinator()
    let keeper = SessionKeeper()
    let notices = TaskNotices()
    @Published var startOnHome = true
    @Published private(set) var paused = false
    @Published private(set) var shortcutRevision = 0
    private var unlockWatch: AnyCancellable?
    private var keeperWatch: AnyCancellable?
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
    private var museCalls = 0
    private var lastMuseCall = Date.distantPast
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
        guard !busy else { return "現在の依頼が終わるまでお待ちください。" }
        guard !listening else { return "録音を終えてから依頼を開始してください。" }
        guard !setup.developer.downloading else { return "開発者用ファイルの取得が終わるまでお待ちください。" }
        if provider == .muse { return muse.paired ? nil : "設定で Muse を登録してください。" }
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
    @Published var clipboard = UserDefaults.standard.bool(forKey: "local.deviceClipboard") {
        didSet { UserDefaults.standard.set(clipboard, forKey: "local.deviceClipboard") }
    }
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
            .sink { [weak self] _ in
                guard let self else { return }
                self.finishTask("画面がロックされたため依頼を停止しました。解除後に接続を復帰します。", result: .interrupted)
                self.setup.allowRecovery(false)
                self.setup.stop("ロック解除を待っています。", keepStandby: true)
                self.keeper.stop()
            }
        unlockWatch = NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in self?.restoreStandby() }
        keeperWatch = keeper.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        keeper.onInterrupted = { [weak self] in
            guard let self else { return }
            if self.busy { self.finishTask("通話などで待機が中断したため依頼を停止しました。接続は自動で復帰します。", result: .interrupted) }
        }
        notices.onApproval = { [weak self] id, allowed in
            guard let self, self.approval?.id == id else { return }
            self.approve(allowed)
        }
        notices.onStop = { [weak self] in self?.finishTask("通知から依頼を停止しました。") }
        notices.onNextTask = { [weak self] text in
            guard let self, self.provider != .muse, !self.busy, self.setup.standby, self.keeper.running,
                  UIApplication.shared.isProtectedDataAvailable else { return }
            self.goal = String(text.prefix(4000))
            Task { await self.start() }
        }

        device.audioPlaying = { [weak self] in self?.keeper.playing == true }
        device.onDisconnect = { [weak self] in
            guard let self, self.busy, self.grant != nil else { return }
            let reason = self.state == .checkingReadiness ? "画面または入力の準備が一時的に整わなくなった" : "接続状態が変わった"
            self.finishTask("\(reason)ため依頼を停止しました。実行済みの入力は繰り返しません。", result: .interrupted)
        }
        setupWatch = setup.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        muse.onInvoke = { [weak self] command, params in
            guard let self, self.provider == .muse else { return ["ok": false, "error": "Muse inactive"] }
            self.museCalls += 1
            defer { self.museCalls -= 1; self.lastMuseCall = Date() }
            return await self.controller.invoke(command, params)
        }
        watch = muse.$connected.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected, let self, self.provider == .muse, self.busy { self.finishTask("Muse の接続が切れたため依頼を停止しました。", result: .interrupted) }
        }
    }

    func connect(_ deviceID: String? = nil) {
        guard !busy, !listening else { return }
        message = ""
        keeper.start()
        setup.allowRecovery(true)
        setup.connect(deviceID)
    }
    func pair() {
        guard !busy, !listening else { return }
        keeper.start(); setup.allowRecovery(true); setup.connect(pair: true)
    }

    func restoreStandby() {
        guard setup.standby, UIApplication.shared.isProtectedDataAvailable, !listening else { return }
        keeper.start()
        setup.allowRecovery(UIApplication.shared.applicationState != .background || keeper.running)
        if UIApplication.shared.applicationState == .active,
           state == .needsAction(.unlockPhone) || state == .needsAction(.portraitRequired) {
            setup.connect()
        }
    }

    func receiveShortcut(_ request: String) {
        guard !busy else { message = "実行中の依頼を終えてから、新しい依頼を開始してください。"; return }
        goal = String(request.prefix(4000)); shortcutRevision += 1
        guard provider != .muse else { message = "Muse は録音ボタン、または接続済みの Muse から依頼してください。文字のショートカットは GPT・Claude で使えます。"; return }
        restoreStandby()
        Task {
            await chatGPT.restoreModelsIfNeeded()
            let modelDeadline = ContinuousClock.now + .seconds(20)
            while chatGPT.working, ContinuousClock.now < modelDeadline { try? await Task.sleep(for: .milliseconds(100)) }
            guard canStart, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let deadline = ContinuousClock.now + .seconds(10)
            while UIApplication.shared.applicationState != .active, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard UIApplication.shared.applicationState == .active, canStart else { return }
            startOnHome = true
            await start()
        }
    }

    func backgrounded() {
        device.trace("background")
        guard !listening else { return }
        setup.allowRecovery(setup.standby && keeper.running && UIApplication.shared.isProtectedDataAvailable)
    }

    func record() async {
        guard !listening, !busy else { return }
        listening = true
        defer { listening = false; restoreStandby() }
        setup.allowRecovery(false)
        keeper.stop()
        setup.stop("録音中は画面の接続を休止します。", keepStandby: true)
        while state == .stopping { try? await Task.sleep(for: .milliseconds(50)) }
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
        do {
            try history?.start(provider: provider.rawValue, model: provider == .openAI ? chatGPT.model : model)
            records = history?.records ?? []
        } catch { message = "履歴を保存できないため開始しませんでした"; return }
        completedActions = 0
        busy = true
        let preparation = UUID()
        preparing = preparation
        setup.enableStandby(); keeper.start(); setup.allowRecovery(true)
        message = "接続を準備しています"
        do {
            await notices.requestPermission()
            guard preparing == preparation else { return }
            try await setup.ensureReady()
            guard preparing == preparation else { return }
            if provider == .muse, !muse.connected {
                muse.connect()
                let until = ContinuousClock.now + .seconds(15)
                while !muse.connected, ContinuousClock.now < until, preparing == preparation {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard muse.connected else { throw LocalFailure("Muse に接続できませんでした。設定を確認してください。") }
            }
        } catch {
            if preparing == preparation { finishTask((error as? LocalFailure)?.message ?? "接続の準備が中断しました。", result: .failed) }
            return
        }
        if provider == .openAI {
            message = "ChatGPT のログインを確認しています"
            do {
                let key = try await chatGPT.accessToken()
                guard preparing == preparation else { return }
                runKey = key
            } catch {
                if preparing == preparation { finishTask((error as? LocalFailure)?.message ?? "ChatGPT にログインしてください。") }
                return
            }
        }
        guard preparing == preparation else { return }
        if state == .checkingReadiness {
            do { try await setup.ensureReady() }
            catch {
                if preparing == preparation { finishTask("画面を準備できませんでした。") }
                return
            }
        }
        guard preparing == preparation else { return }
        guard state.isReady else { finishTask(); return }
        message = "操作時間を確保しています"
        window.begin(keepAlive: keeper.running, tick: { [weak self] seconds in
            guard let self else { return }
            self.remaining = seconds
            guard self.grant == nil else { return }
            guard self.state.isReady, self.provider != .muse || self.muse.connected else { self.finishTask(); return }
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
                case .failed(let reason): self.finishTask(reason)
                case .noReply: self.finishTask("Muse から返信がありませんでした")
                case .replied:
                    while self.grant == id, self.museCalls > 0 || Date().timeIntervalSince(self.lastMuseCall) < 2.5 {
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    }
                    if self.grant == id {
                        self.finishTask(self.message, result: self.completedActions > 0 ? .partial : .completed)
                    }
                }
            }
        }, ended: { [weak self] reason in self?.finishTask(reason, result: .interrupted) })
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
        device.trace("foreground")
        restoreStandby()
        guard busy, driving else { return }
        paused = true
        if approval == nil { message = "一時停止しています。対象アプリへ戻ると、新しい画面を確認して続けます。" }
    }

    func approve(_ allowed: Bool) {
        guard let approval else { return }
        notices.clearApproval()
        approvals.resolve(id: approval.id, allowed: allowed)
    }

    private func waitForTarget(_ id: UUID) async throws {
        var waited = false
        while UIApplication.shared.applicationState != .background {
            guard grant == id, window.active, !Task.isCancelled else { throw CancellationError() }
            paused = true; waited = true
            try await Task.sleep(for: .milliseconds(150))
        }
        guard grant == id, window.active, !Task.isCancelled else { throw CancellationError() }
        paused = false; driving = true
        if waited { try await Task.sleep(for: .seconds(1)) }
    }

    func authorize(_ intent: ActionIntent, for token: LocalContext) async throws {
        guard context == token else { throw LocalFailure("操作が停止しています") }
        if case .navigation = intent { return } // No OCR-dependent policy for plain navigation.
        let (labels, image) = try await read(after: nil, image: true, ocr: true, for: token)
        guard !ActionPolicy.manualOnly(intent, labels: labels) else {
            throw UserHandoff("パスワードや認証コードの入力は、ご本人で行ってください。")
        }
        guard let prompt = ActionPolicy.review(intent, labels: labels) else { return }
        guard let image else { throw LocalFailure("確認用の画像を取得できません") }
        let request = ApprovalRequest(message: prompt, image: image, intent: intent.base)
        approval = request
        notices.approval(request)
        message = "確認が必要です。通知を長押しして許可するか、MuseDive で内容を確認してください。"
        window.report(completed: completedActions, subtitle: "通知からこの操作を確認してください")
        let allowed = await approvals.wait(id: request.id)
        guard allowed, grant == token.grant, window.active, !Task.isCancelled else {
            approval = nil
            throw UserHandoff("操作が許可されなかったため停止しました")
        }
        message = "対象アプリに戻ってください。画面を確認してから一回だけ実行します。"
        try await waitForTarget(token.grant)
        // A PNG delivered just after the reply can still contain the expanded
        // notification. Allow it to close before asking for a new observation.
        try await Task.sleep(for: .milliseconds(2500))
        guard grant == token.grant, window.active else { throw CancellationError() }
        let (currentLabels, current) = try await read(after: Date(), image: true, ocr: true, for: token)
        approval = nil
        notices.clearApproval()
        var target: (Double, Double)?
        if case .tap(let x, let y, _) = intent.base { target = (x, y) }
        let stableText: ([LocalLabel]) -> [String] = { values in
            values.filter { $0.rect.midY > 0.1 && $0.rect.midY < 0.96 }
                .map { LocalInput.fold($0.text) }.sorted()
        }
        let imageMatches = current.map { Self.similar(image, $0, target: target) } ?? false
        let labelsMatch = stableText(labels) == stableText(currentLabels)
        device.trace("approval.image=\(imageMatches) labels=\(labelsMatch)")
        guard imageMatches, labelsMatch else {
            throw UserHandoff("承認した操作の対象や画面が変わったため実行しませんでした。新しく依頼してください。")
        }
    }

    func inputUncertain(for token: LocalContext) {
        guard grant == token.grant else { return }
        finishTask("操作が途中で止まりました。画面を確認してから新しく依頼してください。接続は維持します。", result: .interrupted) }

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
        message = startOnHome ? "ホームから操作を始めます。" : "対象アプリへ切り替えると操作を始めます。"
        directTask = Task { [weak self] in
            guard let self, self.grant == id else { return }
            do {
                if self.startOnHome, UIApplication.shared.applicationState != .background {
                    try await Task.sleep(for: .milliseconds(500))
                    guard self.grant == id, let homeToken = self.device.context(grant: id) else { throw LocalFailure("画面を準備できませんでした") }
                    // This fixed user-requested Home action is the only foreground input path.
                    try await self.device.emit(.home, for: homeToken, clipboard: false)
                }
                try await self.waitForTarget(id)
                try await Task.sleep(for: .seconds(1))
                self.notices.status("依頼を実行中です。通知から停止できます。", running: true)
                let readyBy = ContinuousClock.now + .seconds(2)
                while self.grant == id, self.context == nil, ContinuousClock.now < readyBy {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard self.grant == id, let token = self.context else { throw LocalFailure("接続を確認してください") }
                let first = Date()
                var firstFrame = true
                @MainActor func capture() async throws -> Data {
                    try await self.waitForTarget(id)
                    guard self.grant == id, self.window.active else { throw LocalFailure("操作を停止しました") }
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
                        do { try await self.waitForTarget(id) } catch { return ["ok":false, "error":"依頼が停止しています"] }
                        guard self.context == token else { return ["ok":false] }
                        self.message = "操作中：" + command
                        return await self.controller.invoke(command, params)
                    })
                if self.grant == id {
                    let unverified = self.history?.records.first?.actions.contains { $0.outcome != .verified } ?? false
                    self.finishTask(result, result: unverified ? .partial : .completed)
                }
            } catch {
                if self.grant == id {
                    self.finishTask((error as? UserHandoff)?.message ?? (error as? LocalFailure)?.message ?? "AI との通信または応答の確認に失敗しました",
                              result: error is UserHandoff ? .needsUser : .failed)
                }
            }
        }
    }

    private static func similar(_ a: Data, _ b: Data, target: (Double, Double)? = nil) -> Bool {
        func sample(_ data: Data) -> ScreenEvidence? {
            guard let cg = UIImage(data: data)?.cgImage else { return nil }
            return ScreenEvidence(image: cg)
        }
        guard let x = sample(a), let y = sample(b) else { return false }
        return x.matches(y, target: target)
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
        notices.clearApproval()
        paused = false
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

    func finishTask(_ reason: String = "依頼を停止しました。接続を保って次の依頼を待ちます。", result: TaskResult = .cancelled) {
        device.trace("task.end.\(result.rawValue)")
        let wasBusy = busy
        endGrant(reason, result: result)
        listening = false; recorder.stop(); clearNote()
        if wasBusy { notices.status(reason, running: false, nextTask: provider != .muse) }
        // End only the input grant. Transport, pairing and standby belong to the session.
        if setup.standby { setup.allowRecovery(UIApplication.shared.isProtectedDataAvailable) }
    }

    func stop(_ reason: String = "待機と接続を停止しました。", result: TaskResult = .cancelled) {
        finishTask(reason, result: result)
        setup.allowRecovery(false)
        muse.disconnect(); setup.stop(reason); keeper.stop()
    }

    var size: LocalInput { device.size }
    var context: LocalContext? {
        guard let grant, window.active, driving, UIApplication.shared.applicationState == .background,
              provider != .muse || muse.connected else { return nil }
        return device.context(grant: grant)
    }

    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        guard event == .input(.releaseAll) || context == token else { throw LocalFailure("Stale input") }
        try await device.emit(event, for: token, clipboard: clipboard, valid: { self.context == token && self.clipboard })
    }

    func upload(_ data: Data, path: String) async -> Bool {
        guard provider == .muse else { return false }
        return await muse.uploadFile(path: path, data: data)
    }

    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext) async throws -> ([LocalLabel], Data?) {
        do {
            return try await device.read(after: after, image: image, ocr: ocr, for: token, valid: { [weak self] in self?.context == token })
        } catch {
            device.trace("read.failed ocr=\(ocr) image=\(image) code=\((error as NSError).code)")
            throw error
        }
    }
}
