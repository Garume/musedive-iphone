import SwiftUI
import CellUse

@main
struct MuseDiveLocal: App {
    @StateObject private var session = LocalSession()
    var body: some Scene {
        WindowGroup {
            LocalView(session: session, muse: session.muse)
        }
    }
}

private struct LocalView: View {
    @ObservedObject var session: LocalSession
    @ObservedObject var muse: MuseBridge
    @State private var confirming = false
    @Environment(\.scenePhase) private var phase
    var body: some View {
        NavigationStack {
            List {
                if session.busy || session.state != .idle || muse.connected || session.listening {
                    Section {
                        Button(role: .destructive) { session.stop() } label: {
                            Label("操作と接続を停止", systemImage: "stop.circle.fill")
                        }
                        if session.remaining > 0 {
                            ProgressView("操作を許可中　残り \(session.remaining) 秒", value: Double(session.remaining), total: 120)
                        }
                    }
                }
                if !session.message.isEmpty {
                    Section { Text(session.message).textSelection(.disabled) }
                }
                Section("1　AI を選択") {
                    Picker("AI", selection: Binding(get: { session.provider }, set: { session.select($0) })) {
                        ForEach(Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).disabled(session.busy || session.listening)
                    if session.provider != .muse {
                        if !session.busy {
                            TextField("モデル名", text: $session.model)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            SecureField("\(session.provider.recipient) API キー", text: $session.apiKey)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                            Text("キーはメモリ内だけで保持し、AI の切り替え時に消去します。API 利用料がかかります。")
                                .font(.footnote).foregroundStyle(.secondary)
                            TextField("例　この画面の英語を日本語に訳して", text: $session.goal, axis: .vertical)
                                .lineLimit(2...5)
                        }
                    } else {
                        museControls
                    }
                }
                Section("2　この iPhone") {
                    connection
                    if !session.busy {
                        Text("Wi-Fi と LocalDevVPN をオンにし、縦向きでロックを解除してください。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("3　操作の許可") {
                    Toggle("日本語などの貼り付けを許可", isOn: $session.clipboard)
                        .disabled(session.busy)
                    if session.clipboard {
                        Text("コピー済みの内容を上書きします。貼り付けに失敗する場合があります。").font(.footnote)
                    }
                    Button(session.provider == .muse ? (session.hasNote ? "録音を送って操作を開始" : "Muse の指示を待つ") : "依頼を開始") { confirming = true }
                        .disabled(!session.canStart)
                    if session.provider != .muse {
                        Text("許可後に操作対象のアプリを開いてください。切り替え後は最大10回、依頼文と画面画像を選択先に送ります。ここに戻ると停止します。").font(.footnote)
                    }
                    Text("画面に映る通知や個人情報も送られます。誤操作で送信や購入が起こり得ます。").font(.footnote)
                }
            }
            .navigationTitle("MuseDive Local")
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: phase) { _, next in
                if next == .active && session.driving { session.stop() }
            }
            .confirmationDialog("最長2分間、\(session.provider.recipient) に画面を送信して操作を許可しますか？",
                                isPresented: $confirming, titleVisibility: .visible) {
                Button("操作を許可") { session.start() }
                Button("キャンセル", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private var museControls: some View {
        Text(muse.status)
        if muse.paired {
            if !muse.connected { Button("Muse に接続") { muse.connect() } }
        } else {
            Text("初回は Mac から Muse のペアリング情報を転送し、アプリを再起動してください。")
        }
        if !session.hasNote {
            if session.listening {
                Button("録音を終える") { session.recorder.stop() }
            } else {
                Button("依頼を録音する（任意）") { Task { await session.record() } }
                    .disabled(session.state != .idle || session.busy)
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
            Text(issue == .tunnel ? "LocalDevVPN の接続と Device IP を確認してください。" : issue.message)
            Button("再接続") { session.connect() }
            Button("ペアリングをやり直す") { session.pair() }
        }
    }
}
