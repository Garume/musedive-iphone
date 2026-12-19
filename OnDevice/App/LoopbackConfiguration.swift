import Foundation

enum LoopbackMode: String, CaseIterable {
    case wireGuard = "WireGuard", shadowrocket = "Shadowrocket", legacy = "LocalDevVPN"

    var usesEmbeddedServer: Bool { self == .wireGuard }

    var connectionHelp: String {
        switch self {
        case .wireGuard: "WireGuard の MuseDive を一度オフにしてからオンにしてください。"
        case .shadowrocket: "Shadowrocket の「設定」→「その他」で「含めるルーティング 10.7.0.1/32」をオンにしてから、Shadowrocket に接続してください。"
        case .legacy: "LocalDevVPN の Tunnel IP を 10.7.1.1/32、Device IP を 10.7.0.1/32 に設定して接続してください。"
        }
    }
}

struct LoopbackConfiguration {
    static let port: UInt16 = 52677
    static let device = "10.7.0.1"
    static let address = "10.7.1.1"
    let clientPrivateKey: String
    let serverPublicKey: String

    init(clientPrivateKey: String, serverPublicKey: String) throws {
        for key in [clientPrivateKey, serverPublicKey] {
            guard let data = Data(base64Encoded: key), data.count == 32, data.base64EncodedString() == key else {
                throw LocalFailure("WireGuard の設定を確認できませんでした。")
            }
        }
        self.clientPrivateKey = clientPrivateKey
        self.serverPublicKey = serverPublicKey
    }

    var text: String {
        """
        [Interface]
        PrivateKey = \(clientPrivateKey)
        Address = \(Self.address)/32
        MTU = 1280

        [Peer]
        PublicKey = \(serverPublicKey)
        AllowedIPs = \(Self.device)/32
        Endpoint = 127.0.0.1:\(Self.port)
        PersistentKeepalive = 15

        """
    }
}
