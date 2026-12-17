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
                Section("1　Muse") {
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
                Section("2　この iPhone") {
                    connection
                    if !session.busy {
                        Text("Wi-Fi と LocalDevVPN をオンにし、縦向きでロックを解除してください。録音は端末に接続する前に行います。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("3　操作の許可") {
                    Toggle("日本語などの貼り付けを許可", isOn: $session.clipboard)
                        .disabled(session.busy)
                    if session.clipboard {
                        Text("コピー済みの内容を上書きします。貼り付けに失敗する場合があります。").font(.footnote)
                    }
                    Button(session.hasNote ? "録音を送って操作を開始" : "Muse の指示を待つ") { confirming = true }
                        .disabled(!session.state.isReady || !muse.connected || session.busy || session.listening)
                    Text("許可中は他のアプリでも画面の画像と文字が Muse に送られ、タップや入力ができます。送信や購入も実行され得ます。").font(.footnote)
                }
            }
            .navigationTitle("MuseDive Local")
            .confirmationDialog("最長2分間、Muse に画面の読み取りと操作を許可しますか？",
                                isPresented: $confirming, titleVisibility: .visible) {
                Button("操作を許可") { session.start() }
                Button("キャンセル", role: .cancel) {}
            }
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
