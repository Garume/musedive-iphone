import Foundation

/// Both AI adapters pass these intents through the same user-confirmation boundary.
enum ActionIntent: Equatable {
    case tap(x: Double, y: Double, count: Int = 1), write(String), key(String), navigation
    indirect case reviewed(ActionIntent, String)
    var base: ActionIntent { if case .reviewed(let value, _) = self { return value.base }; return self }
    var kind: String {
        switch self { case .tap: "tap"; case .write: "type"; case .key: "key"; case .navigation: "navigation"; case .reviewed(let value, _): value.kind }
    }
}

enum ActionPolicy {
    private static let consequential = ["送信", "投稿", "公開", "購入", "注文を確定", "支払", "決済", "送金", "振込", "削除", "消去", "退会", "解約", "登録する", "許可", "同意", "send", "post", "publish", "buy", "purchase", "pay", "checkout", "place order", "transfer", "delete", "erase", "remove", "unsubscribe", "allow", "approve", "accept"]
    static func sensitive(_ text: String) -> Bool {
        let label = LocalInput.fold(text)
        return consequential.contains { word in
            if word.unicodeScalars.contains(where: { $0.value > 127 }) { return label.contains(word) }
            return label.split(whereSeparator: { !$0.isLetter }).contains(Substring(word)) || label == word
        }
    }

    static func manualOnly(_ intent: ActionIntent, labels: [LocalLabel]) -> Bool {
        guard case .write = intent.base else { return false }
        return labels.contains { label in
            let text = LocalInput.fold(label.text)
            return ["パスワード", "確認コード", "認証コード", "password", "verification code", "recovery phrase", "秘密鍵"].contains { text.contains($0) }
        }
    }

    static func review(_ intent: ActionIntent, labels: [LocalLabel]) -> String? {
        switch intent {
        case .reviewed(let value, let reason): return review(value, labels: labels) ?? reason
        case .navigation: return nil
        case .write: return nil // The user's task authorizes ordinary drafting, not submitting.
        case .key(let name):
            guard name == "enter" else { return nil }
            let search = labels.contains { ["検索", "search"].contains(LocalInput.fold($0.text)) }
            return search && !labels.contains(where: { sensitive($0.text) }) ? nil : "Enter キーを押します。現在の入力が送信・確定される場合があります。"
        case .tap(let x, let y, let count):
            let hits = labels.filter { $0.rect.insetBy(dx: -0.015, dy: -0.015).contains(CGPoint(x: x, y: y)) }
            guard let hit = hits.first(where: { sensitive($0.text) }) else { return nil }
            return "「\(hit.text)」を\(count)回タップします。送信先・内容・金額などを画面で確認してから許可してください。"
        }
    }
}

struct ApprovalRequest: Identifiable {
    let id = UUID()
    let message: String
    let image: Data
    let intent: ActionIntent
}

/// One-shot, locally resolved approval. A model response cannot resolve this gate.
@MainActor final class ApprovalGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private(set) var pendingID: UUID?

    func wait(id: UUID) async -> Bool {
        guard pendingID == nil, !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.pendingID = id; self.continuation = continuation
            }
        } onCancel: { Task { @MainActor [weak self] in self?.resolve(id: id, allowed: false) } }
    }

    func resolve(id: UUID, allowed: Bool) {
        guard pendingID == id else { return }
        let reply = continuation
        continuation = nil; pendingID = nil
        reply?.resume(returning: allowed)
    }

    func cancel() { if let id = pendingID { resolve(id: id, allowed: false) } }
}

struct UserHandoff: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
