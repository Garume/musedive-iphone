import SwiftUI
import CellUse
import UniformTypeIdentifiers

@main
struct MuseDiveLocal: App {
    @StateObject private var session = TaskCoordinator.shared
    var body: some Scene {
        WindowGroup {
            LocalView(session: session, muse: session.muse, chatGPT: session.chatGPT, loopback: session.loopback)
        }
    }
}

private struct LocalView: View {
    @ObservedObject var session: TaskCoordinator
    @ObservedObject var muse: MuseBridge
    @ObservedObject var chatGPT: ChatGPTAuth
    @ObservedObject var loopback: LocalLoopback
    @State private var confirming = false
    @State private var importing = false
    @State private var tab = 0
    @State private var acceptedProvider: Provider?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { taskView.navigationTitle("依頼") }
                .tabItem { Label("依頼", systemImage: "play.circle") }.tag(0)
            NavigationStack { setupView.navigationTitle("設定") }
                .tabItem { Label("設定", systemImage: "gearshape") }.tag(1)
            NavigationStack { historyView.navigationTitle("履歴") }
                .tabItem { Label("履歴", systemImage: "clock") }.tag(2)
        }
        .task { session.foregrounded() }
        .onChange(of: session.shortcutRevision) { tab = 0 }
        .task(id: chatGPT.selected) { await chatGPT.restoreModelsIfNeeded() }
        .onChange(of: phase) { _, next in
            if next == .active { session.foregrounded() }
            if next == .background { session.backgrounded() }
        }
        .confirmationDialog("\(session.provider.recipient) に画面を送信して操作を始めますか？",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("開始する") { acceptedProvider = session.provider; Task { await session.start() } }
            if !session.clipboard {
                Button("共有クリップボードへの書き込みも許可して開始") {
                    session.clipboard = true; acceptedProvider = session.provider
                    Task { await session.start() }
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            guard !session.busy, !muse.connected else { return }
            do {
                let urls = try result.get()
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0 && size <= 1_000_000 else { throw LocalFailure("登録ファイルのサイズを確認してください") }
                guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { throw LocalFailure("登録ファイルを読み取れません") }
                session.message = muse.importPairingJSON(text) ?? "Muse の登録情報を読み込みました"
            } catch { session.message = (error as? LocalFailure)?.message ?? "ファイルを読み込めませんでした" }
        }
    }

    private var taskView: some View {
        List {
            Section {
                Text(session.provider == .muse ? "Muse に依頼して、この iPhone を操作します。" : "やってほしいことを書いて開始します。接続は自動で準備し、終了後も次の依頼を待ちます。")
                if session.setup.standby {
                    Label(session.state.isReady ? "接続中・続けて依頼できます" : "接続を準備しています", systemImage: session.state.isReady ? "checkmark.circle.fill" : "arrow.clockwise")
                        .foregroundStyle(session.state.isReady ? .green : .secondary)
                }
                if !session.keeper.message.isEmpty { Text(session.keeper.message).font(.footnote) }
                if !session.message.isEmpty { Text(session.message).foregroundStyle(.secondary) }
                if session.busy {
                    Text("残り \(session.remaining) 秒・入力後の画面を確認 \(session.completedActions) 回")
                        .monospacedDigit()
                    Button("この依頼を停止", role: .destructive) { session.finishTask() }
                }
            }
            if let approval = session.approval {
                Section("この操作を確認してください") {
                    Text(approval.message)
                    if let image = UIImage(data: approval.image) {
                        Image(uiImage: image).resizable()
                            .frame(width: 160, height: 160 * image.size.height / image.size.width)
                            .overlay {
                                if case .tap(let x, let y, _) = approval.intent {
                                    GeometryReader { geometry in
                                        Circle().stroke(.red, lineWidth: 3).frame(width: 24, height: 24)
                                            .position(x: geometry.size.width * x, y: geometry.size.height * y)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity).privacySensitive()
                    }
                    Text("対象アプリにいる場合は、通知を長押しして許可できます。ここで許可した場合は対象アプリへ戻ってください。")
                        .font(.footnote)
                    Button("この一回を許可する") { session.approve(true) }
                    Button("実行せず停止", role: .destructive) { session.finishTask("本人が操作を中止しました", result: .needsUser) }
                }
            }
            if !session.busy {
                Section("依頼する内容") {
                    if session.provider == .muse { museControls }
                    else {
                        TextField("例　この画面の英語を日本語に訳して", text: $session.goal, axis: .vertical).lineLimit(3...8)
                        Button("画面を説明する") { session.startOnHome = false; session.goal = "この画面に何が表示されているか、日本語で短く説明してください。画面の操作はしないでください。" }
                    }
                    if session.provider != .muse {
                        Button("操作を試す：電卓で 12 × 3") {
                            session.startOnHome = true
                            session.goal = "電卓アプリを開いて 12 × 3 を計算し、結果を画面で確認して教えてください。"
                        }
                        Picker("開始する場所", selection: $session.startOnHome) {
                            Text("ホームから自動で始める").tag(true)
                            Text("自分で対象アプリに切り替える").tag(false)
                        }
                        Toggle("日本語などの貼り付けを許可", isOn: $session.clipboard)
                        Text("貼り付けはクリップボードを上書きします。内容は自動消去されず、ほかの Apple 端末に同期される場合があります。").font(.footnote)
                    }
                    Button(session.provider == .muse ? "Muse の依頼を開始" : "依頼を開始") {
                        if acceptedProvider == session.provider { Task { await session.start() } }
                        else { confirming = true }
                    }
                        .disabled(!session.canStart)
                    if let reason = session.startBlockReason {
                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                    }
                    if !session.state.isReady { Text("開始時に自動で接続します。初回の準備が必要な場合は設定で案内します。").font(.footnote)
                        Button("iPhone の準備を開く") { tab = 1 } }
                    else if session.provider == .openAI, !chatGPT.ready {
                        if chatGPT.account?.tokens != nil {
                            Button("モデル一覧を更新") { Task { await chatGPT.refreshModels() } }
                                .disabled(chatGPT.working)
                        } else { Button("ChatGPT の設定を開く") { tab = 1 } }
                    }
                }
                Section {
                    Text("画面画像は選んだ AI に送られます。通常のタップと入力は続けて実行します。送信・購入・削除などは通知またはアプリで確認します。日本語の貼り付けはクリップボードを上書きします。")
                    Text(session.keeper.running ? "一回の依頼は最長10分、AI の判断は最大40回です。終了後も接続を保ちます。" : "待機を維持できないときは iOS が許可する時間だけ実行します。アプリを開くと接続を復帰します。")
                    Text("アプリに戻ると操作を一時停止し、対象アプリに戻ると画面を確認して続けます。入力の途中で中断した場合は、その依頼を終了します。")
                }.font(.footnote).foregroundStyle(.secondary)
            }
        }.scrollDismissesKeyboard(.interactively)
    }

    private var setupView: some View {
        List {
            Section("1　使う AI") {
                Picker("AI", selection: Binding(get: { session.provider }, set: { session.select($0) })) {
                    ForEach(Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(session.busy || session.listening || chatGPT.working)
                if session.provider == .openAI { chatGPTControls }
                else if session.provider == .muse { museControls }
                else {
                    TextField("モデル名", text: $session.model).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Anthropic API キー", text: $session.apiKey).privacySensitive()
                    Text("Claude は別料金の API を使います。キーはアプリ終了時に消えます。")
                }
            }.disabled(session.busy)
            Section("2　この iPhone の準備") {
                if session.state == .idle && !session.setup.recovering {
                    Picker("接続用アプリ", selection: $loopback.mode) {
                        ForEach(LocalLoopback.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.disabled(loopback.checking)
                    if loopback.mode.usesEmbeddedServer {
                        Link("WireGuard を入手", destination: URL(string: "https://apps.apple.com/app/id1441195209")!)
                        Button("WireGuard の設定を作る") { loopback.exportConfiguration() }
                        if let url = loopback.configurationURL {
                            ShareLink("MuseDive.conf を保存・共有", item: url)
                            Text("WireGuard の＋から読み込み、MuseDive をオンにして戻ってください。このファイルは公開しないでください。")
                                .font(.footnote)
                        }
                    } else {
                        Text(loopback.mode.connectionHelp)
                        if loopback.mode == .shadowrocket {
                            Text("他の VPN をオフにしてください。端末全体の通信にも設定が適用されます。プロキシを使わない場合は「ダイレクト」を選びます。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if !loopback.message.isEmpty { Text(loopback.message).font(.footnote) }
                connection
                if session.setup.developer.downloading { ProgressView(session.setup.developer.progress) }
                else if !session.setup.developer.progress.isEmpty { Text(session.setup.developer.progress).font(.footnote) }
                if !session.setup.message.isEmpty { Text(session.setup.message).font(.footnote) }
                Text("Wi-Fi と接続用アプリをオンにし、縦向きでロックを解除してください。")
                    .font(.footnote).foregroundStyle(.secondary)
                if session.state != .idle || session.setup.developer.downloading {
                    Button("準備と接続を停止", role: .destructive) { session.stop() }
                }
            }.disabled(session.busy)
            Section("3　接続の待機") {
                Toggle("続けて依頼できるように待機", isOn: Binding(get: { session.setup.standby }, set: { enabled in
                    if enabled { session.connect() } else { session.stop() }
                }))
                Text("待機中は無音の再生で接続を維持します。位置情報やマイクは使いません。電池を消費するため、使い終わったらオフにしてください。ロックや通話で操作が中断した場合、入力を繰り返さず接続だけ復帰します。")
                    .font(.footnote)
            }
            Section("4　文字入力") {
                Toggle("日本語などの貼り付けを許可", isOn: $session.clipboard).disabled(session.busy)
                Text("貼り付けはクリップボードを上書きします。内容は自動消去されず、ほかの Apple 端末に同期される場合があります。").font(.footnote)
                Text("許可するとコピー済みの内容を上書きします。依頼に沿った通常の文字入力は、一回ずつの確認なしで進めます。")
                    .font(.footnote)
            }
            Section("アプリの期限") {
                if let expiration = session.expiration {
                    Text("署名の期限：\(expiration.formatted(date: .abbreviated, time: .shortened))")
                    if expiration.timeIntervalSinceNow < 2 * 86400 { Text("期限が近づいています。インストールに使った方法で署名を更新してください。").foregroundStyle(.orange) }
                } else { Text("署名の期限を読み取れませんでした。署名に使ったアプリでも確認してください。") }
                Text("署名の自動更新は行いません。操作を止めてから更新してください。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.scrollDismissesKeyboard(.interactively)
    }

    private var historyView: some View {
        List {
            Section {
                Text("画面画像・依頼文・入力内容は履歴に保存しません。送信済みでも効果を確かめられなかった操作は、未確認として残します。")
                    .font(.footnote).foregroundStyle(.secondary)
                if session.records.isEmpty { Text("まだ履歴がありません") }
                ForEach(session.records) { run in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(run.provider)　\(run.started.formatted(date: .abbreviated, time: .shortened))")
                        Text(resultText(run.result)).font(.headline)
                        Text("入力 \(run.actions.count) 回・効果未確認 \(run.actions.filter { $0.outcome != .verified }.count) 回")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Button("履歴を消す", role: .destructive) { session.clearHistory() }.disabled(session.busy)
        }
    }

    private func resultText(_ result: TaskResult?) -> String {
        switch result {
        case .completed: "終了"
        case .partial: "終了・入力の効果は未確認"
        case .needsUser: "本人の操作が必要"
        case .cancelled: "停止"
        case .failed: "失敗"
        case .interrupted: "中断・自動では再開しません"
        case nil: "実行中"
        }
    }

    @ViewBuilder private var chatGPTControls: some View {
        if !chatGPT.profiles.isEmpty {
            Picker("ChatGPT アカウント", selection: Binding(get: { chatGPT.selected }, set: { chatGPT.select($0) })) {
                ForEach(chatGPT.profiles) { Text($0.label).tag($0.id) }
            }.disabled(chatGPT.working)
        }
        if chatGPT.account?.tokens == nil {
            Button("ChatGPT で続ける") { Task { await chatGPT.signIn() } }.disabled(chatGPT.working)
        } else {
            Label("ChatGPT の契約枠で利用", systemImage: "checkmark.circle")
            if !chatGPT.models.isEmpty {
                Picker("モデル", selection: $chatGPT.model) {
                    ForEach(chatGPT.models) { Text($0.name).tag($0.id) }
                }.disabled(chatGPT.working)
            }
            Button("モデル一覧を更新") { Task { await chatGPT.refreshModels() } }.disabled(chatGPT.working)
            Button("ログアウト", role: .destructive) { Task { await chatGPT.signOut() } }.disabled(chatGPT.working)
        }
        if !chatGPT.profiles.isEmpty {
            Button("別のアカウント・ワークスペースを追加") { Task { await chatGPT.signIn(add: true) } }.disabled(chatGPT.working)
        }
        if chatGPT.working { ProgressView("ChatGPT に接続中") }
        if !chatGPT.message.isEmpty { Text(chatGPT.message).font(.footnote) }
        Text("API キーは不要です。ChatGPT 側で許可した利用枠を消費します。ログイン情報はこの端末のキーチェーンに保存します。")
            .font(.footnote).foregroundStyle(.secondary)
        Link("ChatGPT で使用量と接続を確認", destination: URL(string: "https://chatgpt.com/#settings")!)
    }

    @ViewBuilder private var museControls: some View {
        Text(muse.status)
        if muse.paired {
            if !muse.connected { Button("Muse に接続") { muse.connect() } }
        } else {
            Text("Muse の登録情報を読み込んでください。新規の登録には、現在の Muse の手順で別端末が必要です。")
        }
        Button("Muse の登録情報をファイルから読み込む") { importing = true }
            .disabled(session.busy || muse.connected || session.listening)
        if !session.hasNote {
            if session.listening {
                Button("録音を終える") { session.recorder.stop() }
            } else {
                Button("依頼を録音する（任意）") { Task { await session.record() } }
                    .disabled(session.busy)
            }
        } else {
            Button("録音を破棄", role: .destructive) { session.clearNote() }.disabled(session.busy)
        }
    }

    @ViewBuilder private var connection: some View {
        switch session.state {
        case .idle:
            Button("この iPhone に接続") { session.connect() }.disabled(session.listening)
        case .pairingRequired:
            Button("初回ペアリングを開始") { session.pair() }
        case .pairing(let code):
            Text("設定 → プライバシーとセキュリティ → デベロッパモードで MuseDive Local を選択してください。コードはアプリに戻って確認できます。")
            if let code { Text(code).font(.title.monospacedDigit()).privacySensitive() }
        case .chooseDevice(let devices):
            ForEach(devices) { device in Button(device.name) { session.connect(device.id) } }
        case .startingTunnel, .connecting, .checkingReadiness:
            ProgressView("画面と入力の接続を確認中")
        case .ready:
            Label("画面と入力の準備ができました", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .stopping:
            ProgressView("切断中")
        case .needsAction(let issue):
            if issue == .tunnel {
                Text(loopback.mode.connectionHelp)
            } else if session.setup.developerPreparationFailed {
                Text("開発者用ファイルの準備に失敗しました。下の診断コードで停止した箇所を確認できます。")
            } else if issue == .prepareServices {
                Text("画面と入力を使うためのファイルの準備が必要です。下のボタンから取得・導入できます。")
            } else { Text(issue.message) }
            if issue == .prepareServices || session.setup.developerPreparationFailed {
                Button("必要なファイルを取得して準備する") { session.setup.developer.prepare() }
                    .disabled(session.setup.developer.downloading || session.setup.preparing)
                Text("固定した配布元から約18MBを取得し、内容を検証してから Apple の署名を受けて導入します。取得済みのファイルは再利用します。")
                    .font(.footnote)
            }
            Button("再接続") { session.connect() }
            Button("ペアリングをやり直す") { session.pair() }
        }
    }
}
