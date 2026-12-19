import AuthenticationServices
import Combine
import CryptoKit
import Network
import Security
import UIKit

@MainActor final class ChatGPTAuth: ObservableObject {
    struct Profile: Codable, Identifiable {
        let id: String // Issued client ID; separate registrations can share an email.
        let subject: String
        let email: String?
        let nonce: String
        var tokens: ChatGPTProtocol.Credentials?
        var label: String { (email ?? "ChatGPT") + " · " + id.suffix(6) }
    }
    private struct Vault: Codable {
        var host = "urn:uuid:" + UUID().uuidString.lowercased()
        var profiles = [Profile]()
        var selected = ""
    }
    @Published private var vault: Vault?
    @Published private(set) var working = false
    @Published private(set) var message = ""
    @Published private(set) var models = [ChatGPTProtocol.Model]()
    @Published var model = ""
    private var login: ChatGPTBrowser?
    private let service = (Bundle.main.bundleIdentifier ?? "MuseDiveLocal") + ".chatgpt"
    var profiles: [Profile] { vault?.profiles ?? [] }
    var selected: String { vault?.selected ?? "" }
    var account: Profile? { profiles.first { $0.id == selected } }
    var ready: Bool { account?.tokens != nil && models.contains { $0.id == model } && !working }

    init() {
        do {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service, kSecAttrAccount as String: "session",
                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { try save(Vault()) }
            else if status == errSecSuccess, let data = result as? Data { vault = try JSONDecoder().decode(Vault.self, from: data) }
            else { throw LocalFailure("ChatGPT の保存情報を読み取れません。ロックを解除して再起動してください。") }
        } catch { message = (error as? LocalFailure)?.message ?? "ChatGPT の保存情報を読み取れませんでした。" }
    }

    private func save(_ next: Vault) throws {
        let data = try JSONEncoder().encode(next)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service, kSecAttrAccount as String: "session"]
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LocalFailure("ChatGPT のログイン情報を安全に保存できませんでした。") }
        vault = next
    }

    func select(_ id: String) {
        guard !working, var next = vault, next.profiles.contains(where: { $0.id == id }) else { return }
        next.selected = id
        do { try save(next); models = []; model = ""; message = "モデル一覧を更新してください。" }
        catch { message = "アカウントの切り替えを保存できませんでした。" }
    }

    func signIn(add: Bool = false) async {
        guard !working, let vault else { return }
        working = true
        message = "ChatGPT のログイン画面を開きます"
        defer { working = false; login = nil }
        let old = add ? nil : account
        do {
            let browser = ChatGPTBrowser()
            login = browser
            let redirect = try await browser.listen()
            let attempt = ChatGPTProtocol.Attempt(redirect: redirect, state: try Self.random(), nonce: try Self.random(),
                                                  verifier: try Self.random(), clientID: old?.id)
            defer { browser.cancel() }
            let url = attempt.authorization(host: vault.host,
                challenge: ChatGPTProtocol.encode64(Data(SHA256.hash(data: Data(attempt.verifier.utf8)))), email: old?.email)
            let callback = try await browser.authorize(url, attempt: attempt)
            let result = try attempt.callback(callback)
            let data = try await Self.fetch(attempt.exchange(code: result.code, client: result.client))
            let tokens = try ChatGPTProtocol.Credentials.parse(data)
            guard let jwt = tokens.idToken else { throw LocalFailure("ChatGPT の本人確認情報がありません。") }
            let identity = try await Self.verify(jwt, client: result.client, nonce: attempt.nonce, subject: old?.subject)
            var next = self.vault!
            let profile = Profile(id: result.client, subject: identity.0, email: identity.1,
                                  nonce: attempt.nonce, tokens: tokens)
            next.profiles.removeAll { $0.id == profile.id }
            next.profiles.append(profile)
            next.selected = profile.id
            try save(next)
            models = []; model = ""
            try await loadModels(tokens.access)
            message = "ChatGPT の契約枠を使います。使用量は ChatGPT 側で確認できます。"
        } catch { message = (error as? LocalFailure)?.message ?? "ログインを完了できませんでした。もう一度お試しください。" }
    }

    // Credentials survive app updates/restarts; the account's model list does not.
    // Only the normal refresh path may use a refresh token, under working.
    func restoreModelsIfNeeded() async {
        guard account?.tokens != nil, !ready, !working else { return }
        await refreshModels()
    }

    func refreshModels() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do { let token = try await access(); try await loadModels(token); message = "モデル一覧を更新しました。" }
        catch { message = (error as? LocalFailure)?.message ?? "モデル一覧を更新できませんでした。" }
    }

    private func loadModels(_ token: String) async throws {
        var request = URLRequest(url: URL(string: ChatGPTProtocol.resource + "/models")!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let list = try ChatGPTProtocol.models(await Self.fetch(request))
        models = list
        if !list.contains(where: { $0.id == model }) { model = list.first?.id ?? "" }
        guard !list.isEmpty else { throw LocalFailure("この接続で使えるモデルがありません。ChatGPT 側の設定を確認してください。") }
    }

    func accessToken() async throws -> String {
        guard !working else { throw LocalFailure("ChatGPT のログイン処理が完了するまでお待ちください。") }
        working = true
        defer { working = false }
        return try await access()
    }

    // All callers hold working. A rotating refresh token is never used concurrently.
    private func access() async throws -> String {
        guard let profile = account, let old = profile.tokens else { throw LocalFailure("ChatGPT にログインしてください。") }
        if old.expires.timeIntervalSinceNow > 150 { return old.access }
        let request = ChatGPTProtocol.post("/api/accounts/oauth/token", ["grant_type": "refresh_token",
            "client_id": profile.id, "refresh_token": old.refresh, "resource": ChatGPTProtocol.resource])
        do {
            let data = try await Self.fetch(request)
            let tokens = try ChatGPTProtocol.Credentials.parse(data, previous: old)
            if let jwt = tokens.idToken {
                let parts = jwt.split(separator: ".").map(String.init)
                let claims = parts.count == 3 ? ChatGPTProtocol.decode64(parts[1]).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
                _ = try await Self.verify(jwt, client: profile.id, nonce: claims?["nonce"] == nil ? nil : profile.nonce, subject: profile.subject)
            }
            var next = vault!
            guard let index = next.profiles.firstIndex(where: { $0.id == profile.id }) else { throw CancellationError() }
            next.profiles[index].tokens = tokens
            try save(next)
            return tokens.access
        } catch {
            // A refresh may have rotated even if its response or persistence failed.
            // Never reuse the old refresh token after an ambiguous outcome.
            var next = vault!
            if let index = next.profiles.firstIndex(where: { $0.id == profile.id }) { next.profiles[index].tokens = nil }
            vault = next
            models = []; model = ""
            try save(next)
            throw LocalFailure("ChatGPT のログインを更新できませんでした。もう一度ログインしてください。")
        }
    }

    func signOut() async {
        guard !working, let profile = account, var next = vault else { return }
        working = true
        defer { working = false }
        var revoked = profile.tokens == nil
        if let tokens = profile.tokens {
            let request = ChatGPTProtocol.post("/api/accounts/oauth/revoke", ["token": tokens.refresh,
                "token_type_hint": "refresh_token", "client_id": profile.id])
            for delay in [0, 1, 2] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                if (try? await Self.fetch(request)) != nil { revoked = true; break }
            }
        }
        if let index = next.profiles.firstIndex(where: { $0.id == profile.id }) { next.profiles[index].tokens = nil }
        do {
            try save(next); models = []; model = ""
            message = revoked ? "ログアウトしました。" : "端末のログイン情報を消去しました。サーバー側の解除は確認できていません。ChatGPT の設定からこの接続を解除してください。"
        } catch { message = "保存情報の消去に失敗しました。もう一度ログアウトしてください。" }
    }

    private static func fetch(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 35
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000 else {
            throw LocalFailure("ChatGPT との接続を確認できません。ログイン状態と利用枠を確認してください。")
        }
        return data
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw LocalFailure("ログインを準備できませんでした。")
        }
        return ChatGPTProtocol.encode64(Data(bytes))
    }

    private static func verify(_ jwt: String, client: String, nonce: String?, subject: String?) async throws -> (String, String?) {
        let data = try await fetch(URLRequest(url: URL(string: ChatGPTProtocol.issuer + "/.well-known/jwks.json")!))
        let claims = try ChatGPTSignature.verify(jwt, jwks: data)
        return try ChatGPTProtocol.identity(claims, client: client, nonce: nonce, subject: subject)
    }
}

// Bind only 127.0.0.1. The system authentication sheet stays open while the loopback callback arrives.
@MainActor private final class ChatGPTBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var listener: NWListener?
    private var session: ASWebAuthenticationSession?
    private var result: CheckedContinuation<URL, Error>?
    private var sockets = [NWConnection]()
    private var deadline: Task<Void, Never>?
    private var attempt: ChatGPTProtocol.Attempt?

    func listen() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            var waiting = true
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard waiting else { return }
                    if case .ready = state, let port = listener.port {
                        waiting = false
                        continuation.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)/auth/callback")!)
                    } else if case .failed = state {
                        waiting = false
                        self?.cancel()
                        continuation.resume(throwing: LocalFailure("ログインの受信口を開けませんでした。"))
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in Task { @MainActor in self?.receive(connection) } }
            listener.start(queue: .main)
        }
    }

    func authorize(_ url: URL, attempt: ChatGPTProtocol.Attempt) async throws -> URL {
        self.attempt = attempt
        return try await withCheckedThrowingContinuation { continuation in
            result = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
                Task { @MainActor in self?.finish(.failure(LocalFailure("ログインをキャンセルしました。"))) }
            }
            session.presentationContextProvider = self
            self.session = session
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(300)); self?.finish(.failure(LocalFailure("ログインが時間切れになりました。"))) }
                catch {}
            }
            if !session.start() { finish(.failure(LocalFailure("ChatGPT のログイン画面を開けませんでした。"))) }
        }
    }

    private func receive(_ connection: NWConnection) {
        guard sockets.count < 8, result != nil else { connection.cancel(); return }
        sockets.append(connection)
        connection.start(queue: .main)
        read(connection, buffered: Data())
    }

    private func read(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, let attempt = self.attempt, self.result != nil else { connection.cancel(); return }
                let buffer = buffered + (data ?? Data())
                guard buffer.count <= 16384, error == nil else { self.close(connection); return }
                guard let text = String(data: buffer, encoding: .utf8), text.contains("\r\n\r\n") else {
                    if complete { self.close(connection) } else { self.read(connection, buffered: buffer) }
                    return
                }
                let fields = text.components(separatedBy: "\r\n")[0].split(separator: " ")
                guard fields.count == 3, fields[0] == "GET", fields[1].hasPrefix("/auth/callback?"),
                      let url = URL(string: "http://127.0.0.1:\(attempt.redirect.port!)" + fields[1]) else { self.close(connection); return }
                // Wrong-state requests cannot cancel a legitimate pending login.
                let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "state" }
                guard state?.count == 1, state?.first?.value == attempt.state else { self.close(connection); return }
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: 38\r\n\r\nReturn to MuseDive Local to continue.\n"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor in self?.finish(.success(url)) }
                })
            }
        }
    }

    private func close(_ connection: NWConnection) { connection.cancel(); sockets.removeAll { $0 === connection } }
    private func finish(_ value: Result<URL, Error>) {
        let continuation = result
        result = nil
        cancel()
        continuation?.resume(with: value)
    }
    func cancel() {
        deadline?.cancel(); deadline = nil
        session?.cancel(); session = nil
        listener?.cancel(); listener = nil
        sockets.forEach { $0.cancel() }; sockets.removeAll()
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}
