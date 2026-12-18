import Foundation
import Combine
import CellUse
import MuseLoopback

@MainActor final class SetupCoordinator: ObservableObject {
    let device = DeviceSession()
    let loopback = LocalLoopback()
    let developer = DeveloperServices()
    @Published private(set) var message = ""
    @Published private(set) var preparing = false
    @Published private(set) var developerPreparationFailed = false
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var installingDeveloperFiles = false
    private var watches: [AnyCancellable] = []

    init() {
        watches = [device.objectWillChange, loopback.objectWillChange, developer.objectWillChange].map {
            $0.sink { [weak self] in self?.objectWillChange.send() }
        }
        watches.append(device.$state.dropFirst().sink { [weak self] state in
            guard let self else { return }
            if state.isReady {
                self.message = "画面と入力の準備ができました"
                self.installingDeveloperFiles = false
                self.developerPreparationFailed = false
            } else if case .needsAction = state, self.installingDeveloperFiles {
                self.developerPreparationFailed = true
                self.installingDeveloperFiles = false
                let diagnostic = DeveloperPreparationDiagnostic(rawValue: md_developer_image_diagnostic())
                switch md_developer_image_status() {
                case 1: self.message = "ファイルは取得済みですが、導入処理を開始する前に接続が終了しました。"
                case 2: self.message = "ファイルの導入中に接続が終了しました。準備は完了していません。"
                case 3: self.message = "ファイルの導入は完了しましたが、画面と入力の接続を確認できませんでした。"
                default: self.message = diagnostic.failureMessage
                }
            }
        })
        watches.append(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.installingDeveloperFiles, md_developer_image_status() == 2 else { return }
            self.message = DeveloperPreparationDiagnostic(rawValue: md_developer_image_diagnostic()).progressMessage
        })
        developer.onPrepared = { [weak self] directory in self?.connect(developerDirectory: directory) }
    }

    func connect(_ deviceID: String? = nil, pair: Bool = false, developerDirectory: URL? = nil) {
        guard device.state != .stopping, !preparing, !developer.downloading else { return }
        task?.cancel()
        message = ""
        developerPreparationFailed = false
        installingDeveloperFiles = developerDirectory != nil
        let id = UUID(); generation = id; preparing = true
        device.state = .startingTunnel
        task = Task {
            defer { if generation == id { preparing = false } }
            guard await loopback.check(), generation == id, !Task.isCancelled else {
                if generation == id { device.state = .needsAction(.tunnel) }; return
            }
            do {
                if let directory = developerDirectory {
                    guard directory.path.withCString({ md_developer_image_set_directory($0) }) == 1 else {
                        throw LocalFailure("開発者用ファイルを読み込めません")
                    }
                    message = "iPhone に接続して、Apple の署名取得とファイルの導入を進めます。完了までこの画面を開いておいてください。"
                } else { _ = md_developer_image_set_directory(nil) }
                try await device.connect(deviceID, pair: pair, preparing: developerDirectory != nil)
            } catch {
                if generation == id {
                    message = (error as? LocalFailure)?.message ?? "接続の準備に失敗しました"
                    device.state = .needsAction(.failed)
                }
            }
        }
    }

    func stop(_ reason: String = "接続を停止しました") {
        message = reason
        developerPreparationFailed = false
        installingDeveloperFiles = false
        task?.cancel(); task = nil; developer.cancel(); loopback.cancelCheck()
        let id = UUID(); generation = id; preparing = false
        device.state = .stopping
        Task {
            await device.disconnect()
            guard generation == id else { return }
            loopback.stop(); device.state = .idle
        }
    }
}
