import Foundation

enum ChatGPTTests {
    static func run() throws -> Int {
        var count = 0
        func check(_ ok: Bool, _ message: String) { precondition(ok, message); count += 1 }
        let callback = URL(string: "http://127.0.0.1:54321/auth/callback")!
        let first = ChatGPTProtocol.Attempt(redirect: callback, state: "test-state", nonce: "test-nonce", verifier: "test-verifier", clientID: nil)
        let returning = ChatGPTProtocol.Attempt(redirect: callback, state: "test-state", nonce: "test-nonce", verifier: "test-verifier", clientID: "oaiapp_one")
        let authorize = first.authorization(host: "urn:uuid:test", challenge: "challenge", email: nil)
        let params = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
        check(authorize.host == "auth.openai.com" && params.contains { $0.name == "client_id" && $0.value == "dynamic_agent_client" }, "dynamic registration")
        check(params.contains { $0.name == "scope" && $0.value?.contains("chatgpt.tokens.use.direct") == true }, "plan usage consent")
        let restored = returning.authorization(host: "urn:uuid:test", challenge: "challenge", email: "a+b@example.com")
        check(!restored.absoluteString.contains("agent_name_hint") && restored.absoluteString.contains("a%2Bb%40example.com"), "returning registration, encoded email")
        let success = try first.callback(URL(string: callback.absoluteString + "?state=test-state&client_id=oaiapp_one&code=code")!)
        check(success.client == "oaiapp_one" && success.code == "code", "issued client ID")
        check(try returning.callback(URL(string: callback.absoluteString + "?state=test-state&code=code")!).client == "oaiapp_one", "returning callback without client")
        for query in ["state=wrong&client_id=oaiapp_one&code=code", "state=test-state&code=code",
                      "state=test-state&client_id=dynamic_agent_client&code=code", "state=test-state&state=other&client_id=oaiapp_one&code=code",
                      "state=test-state&error=access_denied", "state=test-state&client_id=oaiapp_one&code=code&iss=https://example.com"] {
            check((try? first.callback(URL(string: callback.absoluteString + "?" + query)!)) == nil, "reject unbound callback")
        }
        check((try? returning.callback(URL(string: callback.absoluteString + "?state=test-state&client_id=oaiapp_other&code=code")!)) == nil, "cannot replace an account from callback")
        let wrongHost = URL(string: "http://localhost:54321/auth/callback?state=test-state&client_id=oaiapp_one&code=code")!
        check((try? first.callback(wrongHost)) == nil, "exact loopback host")
        let body = String(decoding: first.exchange(code: "a+b&c", client: "oaiapp_one").httpBody!, as: UTF8.self)
        check(body.contains("code=a%2Bb%26c") && body.contains("client_id=oaiapp_one") && !body.contains("dynamic_agent_client"), "exchange only issued ID, safe form")

        let now = Date(timeIntervalSince1970: 1800000000)
        let claims: [String: Any] = ["iss":ChatGPTProtocol.issuer, "aud":"oaiapp_one", "sub":"one", "nonce":"test-nonce", "exp":1800003600.0, "iat":1799999990.0]
        check(try ChatGPTProtocol.identity(claims, client: "oaiapp_one", nonce: "test-nonce", subject: "one", now: now).0 == "one", "bound identity")
        for (field, value) in [("iss", "https://example.com" as Any), ("aud", "oaiapp_other"), ("sub", "other"), ("nonce", "wrong"), ("exp", 1799999999.0), ("iat", 1900000000.0)] {
            var changed = claims; changed[field] = value
            check((try? ChatGPTProtocol.identity(changed, client: "oaiapp_one", nonce: "test-nonce", subject: "one", now: now)) == nil, "reject incorrect identity claim")
        }
        let tokenData = try JSONSerialization.data(withJSONObject: ["access_token":"access", "refresh_token":"rotated", "token_type":"Bearer", "expires_in":3600, "scope":ChatGPTProtocol.scope])
        let credentials = try ChatGPTProtocol.Credentials.parse(tokenData, now: now)
        check(credentials.refresh == "rotated" && credentials.expires == now.addingTimeInterval(3600), "rotating token and expiry")
        let denied = try JSONSerialization.data(withJSONObject: ["access_token":"access", "refresh_token":"rotated", "token_type":"Bearer", "expires_in":3600, "scope":"openid profile"])
        check((try? ChatGPTProtocol.Credentials.parse(denied)) == nil, "identity alone cannot spend plan")
        let models = try ChatGPTProtocol.models(Data(#"{"models":[{"slug":"one","display_name":"First","visibility":"list"},{"slug":"hidden","display_name":"Hidden","visibility":"hide"},{"slug":"two","display_name":"Second","visibility":"list"}]}"#.utf8))
        check(models.map(\.id) == ["one", "two"], "account model list preserves server order")

        let client = DirectClient(provider: .openAI, model: "one", key: "fixture-access")
        let request = try client.request(goal: "test", history: [], jpeg: Data([1]))
        let root = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        check(root["store"] as? Bool == false && root["stream"] as? Bool == true && root["max_output_tokens"] == nil, "subscription request contract")
        var stream = ChatGPTStream()
        check(try stream.line("data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"action\\\":\\\"home\\\"}\"}") == nil, "no action on partial output")
        check(try stream.line("") == nil, "delta event cannot authorize input")
        _ = try stream.line(#"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#)
        check((try? stream.line("")) == nil, "usage limit fails after partial text")
        var complete = ChatGPTStream()
        _ = try complete.line(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"action\":\"home\"}"}]}]}}"#)
        let response = try complete.line("\r")!
        check(try client.decision(response) == .home, "completed SSE response, CRLF")
        #if canImport(Security)
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "OnDevice/Tests/chatgpt-signature.json"))) as! [String: Any]
        let jwt = fixture["token"] as! String
        let jwks = try JSONSerialization.data(withJSONObject: fixture["jwks"]!)
        let verified = try ChatGPTSignature.verify(jwt, jwks: jwks)
        check(verified["sub"] as? String == "fixture-user", "real RSA signature validates with public JWKS")
        var pieces = jwt.split(separator: ".").map(String.init)
        pieces[1] = ChatGPTProtocol.encode64(Data(#"{"sub":"attacker"}"#.utf8))
        check((try? ChatGPTSignature.verify(pieces.joined(separator: "."), jwks: jwks)) == nil, "reject tampered signed identity")
        pieces = jwt.split(separator: ".").map(String.init)
        pieces[0] = ChatGPTProtocol.encode64(Data(#"{"alg":"none","kid":"fixture"}"#.utf8))
        check((try? ChatGPTSignature.verify(pieces.joined(separator: "."), jwks: jwks)) == nil, "reject unsigned identity")
        check((try? ChatGPTSignature.verify(jwt, jwks: Data(#"{"keys":[]}"#.utf8))) == nil, "reject unknown signing key")
        #endif
        return count
    }
}
