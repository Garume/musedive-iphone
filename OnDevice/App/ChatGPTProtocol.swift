import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Public-client flow documented at developers.openai.com/siwc/token-sharing-open-source.
enum ChatGPTProtocol {
    typealias JSON = [String: Any]
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

    struct Attempt {
        let redirect: URL
        let state: String
        let nonce: String
        let verifier: String
        let clientID: String?

        func authorization(host: String, challenge: String, email: String?) -> URL {
            var fields = ["client_id": clientID ?? "dynamic_agent_client", "ext_agent_host_id": host,
                          "redirect_uri": redirect.absoluteString, "response_type": "code",
                          "scope": ChatGPTProtocol.scope, "resource": resource, "state": state,
                          "nonce": nonce, "code_challenge": challenge, "code_challenge_method": "S256"]
            if clientID == nil { fields["agent_name_hint"] = "MuseDive Local" }
            else if let email { fields["login_hint"] = email }
            var url = URLComponents(string: issuer + "/api/accounts/authorize")!
            url.percentEncodedQuery = form(fields)
            return url.url!
        }

        func callback(_ url: URL) throws -> (code: String, client: String) {
            let failure = LocalFailure("ログインの戻り先を確認できませんでした。もう一度ログインしてください。")
            guard url.scheme == redirect.scheme, url.host == "127.0.0.1", url.port == redirect.port,
                  url.path == redirect.path, url.user == nil, url.password == nil, url.fragment == nil,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw failure }
            var values: [String: String] = [:]
            for item in parts.queryItems ?? [] {
                guard values[item.name] == nil, let value = item.value else { throw failure }
                values[item.name] = value
            }
            guard values["state"] == state,
                  values["iss"] == nil || values["iss"] == issuer else { throw failure }
            if values["error"] != nil { throw LocalFailure("ChatGPT でのログインがキャンセルされました。") }
            guard let code = values["code"], !code.isEmpty,
                  let client = clientID ?? values["client_id"], !client.isEmpty, client != "dynamic_agent_client",
                  values["client_id"] == nil || values["client_id"] == client else { throw failure }
            return (code, client)
        }

        func exchange(code: String, client: String) -> URLRequest {
            post("/api/accounts/oauth/token", ["grant_type": "authorization_code", "client_id": client,
                "code": code, "code_verifier": verifier, "redirect_uri": redirect.absoluteString, "resource": resource])
        }
    }

    struct Credentials: Codable {
        let access: String
        let refresh: String
        let idToken: String?
        let scopes: String
        let expires: Date

        static func parse(_ data: Data, previous: Credentials? = nil, now: Date = Date()) throws -> Self {
            guard let row = try JSONSerialization.jsonObject(with: data) as? JSON,
                  let access = row["access_token"] as? String, !access.isEmpty,
                  let refresh = row["refresh_token"] as? String, !refresh.isEmpty,
                  (row["token_type"] as? String)?.lowercased() == "bearer",
                  let seconds = row["expires_in"] as? Double, seconds.isFinite, seconds > 0,
                  let scopes = row["scope"] as? String ?? previous?.scopes else {
                throw LocalFailure("ChatGPT のログイン情報を確認できませんでした。")
            }
            guard Set(scopes.split(separator: " ")).contains("chatgpt.tokens.use.direct") else {
                throw LocalFailure("ChatGPT の契約枠を使う許可がありません。ログイン画面で利用を許可してください。")
            }
            return Self(access: access, refresh: refresh, idToken: row["id_token"] as? String,
                        scopes: scopes, expires: now.addingTimeInterval(seconds))
        }
    }

    struct Model: Identifiable, Equatable {
        let id: String
        let name: String
    }

    static func models(_ data: Data) throws -> [Model] {
        guard let row = try JSONSerialization.jsonObject(with: data) as? JSON,
              let list = row["models"] as? [JSON] else { throw LocalFailure("モデル一覧を取得できませんでした。") }
        var seen = Set<String>()
        return list.compactMap {
            guard $0["visibility"] as? String == "list", let slug = $0["slug"] as? String, !slug.isEmpty,
                  let name = $0["display_name"] as? String, seen.insert(slug).inserted else { return nil }
            return Model(id: slug, name: name)
        }
    }

    // Called only after the cryptographic signature has been verified.
    static func identity(_ row: JSON, client: String, nonce: String?, subject: String?, now: Date = Date()) throws -> (String, String?) {
        let audience = (row["aud"] as? [String]) ?? (row["aud"] as? String).map { [$0] } ?? []
        guard row["iss"] as? String == issuer, audience.contains(client),
              audience.count == 1 || row["azp"] as? String == client,
              row["azp"] == nil || row["azp"] as? String == client,
              let exp = row["exp"] as? Double, exp > now.timeIntervalSince1970,
              let iat = row["iat"] as? Double, iat <= now.timeIntervalSince1970 + 60,
              let sub = row["sub"] as? String, !sub.isEmpty,
              nonce == nil || row["nonce"] as? String == nonce,
              subject == nil || subject == sub else { throw LocalFailure("ChatGPT のアカウントを確認できませんでした。") }
        return (sub, row["email"] as? String)
    }

    static func form(_ fields: [String: String]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }.map {
            $0.key.addingPercentEncoding(withAllowedCharacters: safe)! + "=" + $0.value.addingPercentEncoding(withAllowedCharacters: safe)!
        }.joined(separator: "&")
    }

    static func post(_ path: String, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: issuer + path)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(fields).utf8)
        request.timeoutInterval = 30
        return request
    }

    static func decode64(_ text: String) -> Data? {
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: padded + String(repeating: "=", count: (4 - padded.count % 4) % 4))
    }

    static func encode64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

// An action is usable only after response.completed; deltas never execute phone commands.
struct ChatGPTStream {
    private var data = [String]()
    private var bytes = 0
    mutating func line(_ raw: String) throws -> Data? {
        bytes += raw.utf8.count
        guard bytes <= 2_000_000 else { throw LocalFailure("ChatGPT の応答が大きすぎるため停止しました。") }
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.hasPrefix(" ") { value.removeFirst() }
            data.append(value)
        }
        guard line.isEmpty, !data.isEmpty else { return nil }
        let payload = data.joined(separator: "\n")
        data.removeAll(keepingCapacity: true)
        guard payload != "[DONE]" else { throw LocalFailure("ChatGPT の完了を確認できませんでした。") }
        guard let row = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let type = row["type"] as? String else { throw LocalFailure("ChatGPT の応答を読み取れませんでした。") }
        if ["response.failed", "response.incomplete", "error"].contains(type) {
            let response = row["response"] as? [String: Any] ?? row
            let error = response["error"] as? [String: Any] ?? response
            let code = error["code"] as? String ?? ""
            if code == "subscription_sharing_usage_limit_exceeded" {
                throw LocalFailure("ChatGPT の利用枠に達しました。ChatGPT の設定 → 使用量を確認してください。")
            }
            if code == "subscription_sharing_usage_unavailable" {
                throw LocalFailure("ChatGPT の契約枠を現在利用できません。ChatGPT 側の許可と使用量を確認してください。")
            }
            throw LocalFailure("ChatGPT の応答が完了しなかったため停止しました。")
        }
        guard type == "response.completed", let response = row["response"] as? [String: Any] else { return nil }
        return try JSONSerialization.data(withJSONObject: response)
    }
}
