import Foundation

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
