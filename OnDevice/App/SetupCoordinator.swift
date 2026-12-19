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
    @Published private(set) var standby = UserDefaults.standard.bool(forKey: "local.standby")
    @Published private(set) var recovering = false
    private var recovery = ConnectionRecovery()
    private var recoveryTask: Task<Void, Never>?
    private var recoveryAllowed = false
    private var selectedDevice: String? = UserDefaults.standard.string(forKey: "local.device")
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var installingDeveloperFiles = false
    private var watches: [AnyCancellable] = []

    init() {
        recovery.enabled = standby
        watches = [device.objectWillChange, loopback.objectWillChange, developer.objectWillChange].map {
            $0.sink { [weak self] in self?.objectWillChange.send() }
        }
        watches.append(device.$state.dropFirst().sink { [weak self] state in
            guard let self else { return }
            if state.isReady {
                self.recovery.ready()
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
        watches.append(Timer.publish(every: 2, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.maintain() })
        watches.append(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.installingDeveloperFiles, md_developer_image_status() == 2 else { return }
            self.message = DeveloperPreparationDiagnostic(rawValue: md_developer_image_diagnostic()).progressMessage
        })
        developer.onPrepared = { [weak self] directory in self?.connect(developerDirectory: directory) }
    }

    func connect(_ deviceID: String? = nil, pair: Bool = false, developerDirectory: URL? = nil) {
        guard device.state != .stopping, !preparing, !developer.downloading else { return }
        enableStandby()
        if let deviceID { selectedDevice = deviceID; UserDefaults.standard.set(deviceID, forKey: "local.device") }
        if device.state.isReady, !pair, developerDirectory == nil { return }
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
                try await device.connect(deviceID ?? selectedDevice, pair: pair, preparing: developerDirectory != nil)
            } catch {
                if generation == id {
                    message = (error as? LocalFailure)?.message ?? "接続の準備に失敗しました"
                    device.state = .needsAction(.failed)
                }
            }
        }
    }

    func enableStandby() {
        standby = true; recovery.enabled = true
        UserDefaults.standard.set(true, forKey: "local.standby")
    }

    func allowRecovery(_ allowed: Bool) {
        recoveryAllowed = allowed
        if !allowed { recoveryTask?.cancel(); recoveryTask = nil; recovering = false }
        else { maintain() }
    }

    private func maintain() {
        guard standby, recoveryAllowed, !preparing, !developer.downloading, !installingDeveloperFiles,
              !developerPreparationFailed, recoveryTask == nil,
              let seconds = recovery.delay(for: device.state) else { return }
        recovering = true
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self else { return }
            self.recoveryTask = nil; self.recovering = false
            guard self.standby, self.recoveryAllowed, ConnectionRecovery.canReconnect(self.device.state) else { return }
            self.connect()
        }
    }

    func ensureReady() async throws {
        if device.state.isReady && device.hasFrame { return }
        if !preparing, ConnectionRecovery.canReconnect(device.state) { connect() }
        let deadline = ContinuousClock.now + .seconds(40)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if device.state.isReady && device.hasFrame { return }
            switch device.state {
            case .pairingRequired, .pairing, .chooseDevice, .needsAction:
                throw LocalFailure("設定に接続の案内が表示されています。初回の準備を確認してください。")
            default: break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw LocalFailure("接続の復帰を待っています。\(loopback.mode.rawValue) と Wi-Fi を確認してください。")
    }

    func stop(_ reason: String = "接続を停止しました", keepStandby: Bool = false) {
        if !keepStandby {
            standby = false; recovery.enabled = false
            UserDefaults.standard.set(false, forKey: "local.standby")
        }
        recoveryTask?.cancel(); recoveryTask = nil; recovering = false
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
