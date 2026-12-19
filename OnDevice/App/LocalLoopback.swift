import Combine
import CryptoKit
import MuseLoopback
import Network
import Security
import UIKit

@MainActor final class LocalLoopback: ObservableObject {
    enum Mode: String, CaseIterable { case wireGuard = "WireGuard", legacy = "LocalDevVPN" }
    @Published var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "local.loopback") ?? "") ?? .wireGuard {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "local.loopback") }
    }
    @Published private(set) var checking = false
    @Published private(set) var message = ""
    @Published private(set) var configurationURL: URL?
    private var handle: UnsafeMutableRawPointer?
    private var probe: LoopbackProbe?

    deinit { if let handle { md_loopback_stop(handle) } }

    private struct Keys: Codable {
        let server: Data
        let client: Data
    }

    private func keys() throws -> Keys {
        let service = (Bundle.main.bundleIdentifier ?? "MuseDiveLocal") + ".wireguard"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "keys"]
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &value)
        if status == errSecSuccess, let data = value as? Data {
            let saved = try JSONDecoder().decode(Keys.self, from: data)
            _ = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: saved.server)
            _ = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: saved.client)
            return saved
        }
        guard status == errSecItemNotFound else { throw LocalFailure("接続設定を読み取れません。ロックを解除してアプリを開き直してください。") }
        let created = Keys(server: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                           client: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        var add = query
        add[kSecValueData as String] = try JSONEncoder().encode(created)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw LocalFailure("接続設定を保存できませんでした。") }
        return created
    }

    func exportConfiguration() {
        do {
            let keys = try keys()
            let publicKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keys.server).publicKey.rawRepresentation
            let configuration = try LoopbackConfiguration(clientPrivateKey: keys.client.base64EncodedString(),
                                                           serverPublicKey: publicKey.base64EncodedString())
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MuseDive-WireGuard", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("MuseDive.conf")
            try Data(configuration.text.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            configurationURL = url
            message = "設定をファイルに保存し、WireGuard の＋ → ファイルから作成で読み込んでください。MuseDive をオンにしたら、このアプリに戻ります。"
        } catch { message = (error as? LocalFailure)?.message ?? "WireGuard の設定を作成できませんでした。" }
    }

    private func start() throws {
        if let handle {
            if md_loopback_running(handle) != 0 { return }
            if md_loopback_resume(handle) != 0 { return }
            md_loopback_stop(handle)
            self.handle = nil
        }
        let keys = try keys()
        let client = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keys.client).publicKey.rawRepresentation
        handle = keys.server.withUnsafeBytes { server in
            client.withUnsafeBytes { peer in
                md_loopback_start(server.bindMemory(to: UInt8.self).baseAddress,
                                  peer.bindMemory(to: UInt8.self).baseAddress, LoopbackConfiguration.port)
            }
        }
        guard handle != nil else { throw LocalFailure("接続用の受信口を開けませんでした。別の MuseDive を終了して、もう一度接続してください。") }
    }

    func check() async -> Bool {
        guard !checking else { return false }
        checking = true
        defer { checking = false }
        do {
            if mode == .wireGuard { try start() }
            message = "この iPhone との接続を確認しています"
            let current = LoopbackProbe()
            probe = current
            let success = await current.run()
            if probe === current { probe = nil }
            guard !Task.isCancelled else { return false }
            message = success ? "この iPhone との接続を確認しました" :
                (mode == .wireGuard ? "Wi-Fi を確認し、WireGuard の MuseDive を一度オフにしてからオンにしてください。ほかの VPN は同時に使えません。" : "Wi-Fi と LocalDevVPN の設定を確認してください。")
            return success
        } catch {
            message = (error as? LocalFailure)?.message ?? "この iPhone との接続を準備できませんでした。"
            return false
        }
    }

    func cancelCheck() {
        probe?.finish(false)
        probe = nil
    }

    func stop() {
        cancelCheck()
        message = ""
        if let handle { md_loopback_pause(handle) }
    }
}

// Confirm the complete encrypted round trip. A VPN badge alone is not readiness.
@MainActor private final class LoopbackProbe {
    private var listener: NWListener?
    private var outgoing: NWConnection?
    private var incoming: NWConnection?
    private var completion: CheckedContinuation<Bool, Never>?
    private var timeout: Task<Void, Never>?
    private let challenge = Data(UUID().uuidString.utf8)

    func run() async -> Bool {
        await withCheckedContinuation { continuation in
            completion = continuation
            do {
                let listener = try NWListener(using: .tcp, on: .any)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self, self.completion != nil else { return }
                        switch state {
                        case .ready:
                            guard let port = self.listener?.port else { self.finish(false); return }
                            self.connect(port)
                        case .failed, .cancelled: self.finish(false)
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in self?.accept(connection) }
                }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(8)); self?.finish(false) }
                    catch {}
                }
            } catch { finish(false) }
        }
    }

    private func connect(_ port: NWEndpoint.Port) {
        guard outgoing == nil else { return }
        let connection = NWConnection(host: NWEndpoint.Host(LoopbackConfiguration.device), port: port, using: .tcp)
        outgoing = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.completion != nil else { return }
                switch state {
                case .ready:
                    connection.send(content: self.challenge, completion: .contentProcessed { [weak self] error in
                        if error != nil { Task { @MainActor in self?.finish(false) } }
                    })
                    self.read(connection, collected: Data(), echo: false)
                case .failed, .cancelled: self.finish(false)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        guard completion != nil, incoming == nil,
              case .hostPort(let host, _) = connection.endpoint,
              host == .ipv4(IPv4Address(LoopbackConfiguration.device)!) else { connection.cancel(); return }
        incoming = connection
        connection.start(queue: .main)
        read(connection, collected: Data(), echo: true)
    }

    private func read(_ connection: NWConnection, collected: Data, echo: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: challenge.count) { [weak self, weak connection] data, _, complete, error in
            Task { @MainActor in
                guard let self, let connection, self.completion != nil else { return }
                let result = collected + (data ?? Data())
                guard error == nil, result.count <= self.challenge.count else { self.finish(false); return }
                if result.count < self.challenge.count {
                    if complete { self.finish(false) } else { self.read(connection, collected: result, echo: echo) }
                    return
                }
                guard result == self.challenge else { self.finish(false); return }
                if echo {
                    connection.send(content: result, completion: .contentProcessed { [weak self] error in
                        if error != nil { Task { @MainActor in self?.finish(false) } }
                    })
                } else { self.finish(true) }
            }
        }
    }

    func finish(_ success: Bool) {
        let callback = completion
        completion = nil
        timeout?.cancel(); timeout = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        outgoing?.stateUpdateHandler = nil
        outgoing?.cancel(); outgoing = nil
        incoming?.cancel(); incoming = nil
        callback?.resume(returning: success)
    }
}
