import Foundation
#if canImport(Security)
import Security

enum ChatGPTSignature {
    static func verify(_ jwt: String, jwks data: Data) throws -> [String: Any] {
        let failure = LocalFailure("ChatGPT の署名を確認できませんでした。")
        let pieces = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 3, let header = ChatGPTProtocol.decode64(pieces[0]),
              let body = ChatGPTProtocol.decode64(pieces[1]), let signature = ChatGPTProtocol.decode64(pieces[2]),
              let fields = try JSONSerialization.jsonObject(with: header) as? [String: Any],
              fields["alg"] as? String == "RS256", fields["crit"] == nil, let kid = fields["kid"] as? String,
              let claims = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw failure }

        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = document["keys"] as? [[String: Any]],
              let key = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" }),
              key["alg"] == nil || key["alg"] as? String == "RS256",
              key["use"] == nil || key["use"] as? String == "sig",
              let n = key["n"] as? String, let e = key["e"] as? String,
              let modulus = ChatGPTProtocol.decode64(n), let exponent = ChatGPTProtocol.decode64(e),
              modulus.count >= 256, !exponent.isEmpty else { throw failure }
        func der(_ tag: UInt8, _ data: Data) -> Data {
            var length = data.count
            var count = [UInt8]()
            repeat { count.insert(UInt8(length & 255), at: 0); length >>= 8 } while length > 0
            return Data([tag] + (data.count < 128 ? [UInt8(data.count)] : [0x80 | UInt8(count.count)] + count)) + data
        }
        func integer(_ input: Data) -> Data {
            var value = Data(input.drop(while: { $0 == 0 }))
            if value.isEmpty { value = Data([0]) }
            if value.first! >= 128 { value.insert(0, at: 0) }
            return der(0x02, value)
        }
        let encoded = der(0x30, integer(modulus) + integer(exponent))
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        guard let publicKey = SecKeyCreateWithData(encoded as CFData, attributes as CFDictionary, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((pieces[0] + "." + pieces[1]).utf8) as CFData, signature as CFData, nil) else { throw failure }
        return claims
    }
}
#endif
