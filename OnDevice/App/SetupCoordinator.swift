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
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var watches: [AnyCancellable] = []

    init() {
        watches = [device.objectWillChange, loopback.objectWillChange, developer.objectWillChange].map {
            $0.sink { [weak self] in self?.objectWillChange.send() }
        }
        watches.append(device.$state.dropFirst().sink { [weak self] state in
            guard let self else { return }
            if state.isReady { self.message = "画面と入力の準備ができました" }
            else if case .needsAction = state, md_developer_image_status() < 0 {
                self.message = "開発者用ファイルの導入が完了しませんでした。通信や iOS との対応を確認して、準備をやり直してください。"
            }
        })
        developer.onPrepared = { [weak self] directory in self?.connect(developerDirectory: directory) }
    }

    func connect(_ deviceID: String? = nil, pair: Bool = false, developerDirectory: URL? = nil) {
        guard device.state != .stopping, !preparing, !developer.downloading else { return }
        task?.cancel()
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
                    message = "Apple の署名を取得して iPhone に導入します。完了までこの画面を開いておいてください。"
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

    func stop() {
        message = ""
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
