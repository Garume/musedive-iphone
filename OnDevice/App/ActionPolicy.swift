import Foundation

/// Both AI adapters pass these intents through the same user-confirmation boundary.
enum ActionIntent: Equatable {
    case tap(x: Double, y: Double, count: Int = 1), write(String), key(String), navigation
    var kind: String {
        switch self { case .tap: "tap"; case .write: "type"; case .key: "key"; case .navigation: "navigation" }
    }
}

enum ActionPolicy {
    static func review(_ intent: ActionIntent, labels: [LocalLabel]) -> String? {
        switch intent {
        case .navigation: return nil
        case .write(let text): return "現在選択されている欄に入力します：\n\(text)"
        case .key(let name): return "現在の画面にキー「\(name)」を送ります。送信や削除につながる場合があります。"
        case .tap(let x, let y, let count):
            let hits = labels.filter { $0.rect.contains(CGPoint(x: x, y: y)) }
            guard hits.count == 1 else { return "文字で特定できない場所をタップします（横 \(Int(x * 100))%、縦 \(Int(y * 100))%）。画像で対象を確認してください（\(count)回）。" }
            let label = LocalInput.fold(hits[0].text)
            // A small explicit set of navigation/arithmetic labels, not a claim of semantic risk detection.
            let navigation: Set<String> = ["戻る", "キャンセル", "閉じる", "検索", "メモ", "電卓", "back", "cancel", "close", "search", "notes", "calculator", "+", "−", "×", "÷", "=", ".", "ac", "c"]
            if navigation.contains(label) || (label.count == 1 && "0123456789".contains(label)) { return nil }
            return "「\(hits[0].text)」を\(count)回タップします。実行してよいか確認してください。"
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
