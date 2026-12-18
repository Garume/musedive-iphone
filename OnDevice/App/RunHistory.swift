import Foundation

enum ActionOutcome: String, Codable { case notSent, sentUnverified, verified, interrupted }
enum TaskResult: String, Codable { case completed, partial, needsUser, cancelled, failed, interrupted }

struct RecordedAction: Identifiable, Codable {
    let id: UUID
    let kind: String
    let started: Date
    var outcome: ActionOutcome
}

struct RunRecord: Identifiable, Codable {
    let id: UUID
    let provider: String
    let model: String
    let started: Date
    var ended: Date?
    var result: TaskResult?
    var actions: [RecordedAction] = []
    // No images, prompts, typed text, tokens or arbitrary remote error strings on disk.
}

/// Write-ahead journal. A failed write blocks the next input; interrupted inputs are never replayed.
@MainActor final class RunHistory {
    private let url: URL
    private(set) var records: [RunRecord]
    private(set) var currentID: UUID?

    init(url: URL) throws {
        self.url = url
        records = FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode([RunRecord].self, from: Data(contentsOf: url)) : []
        for i in records.indices where records[i].ended == nil {
            records[i].ended = Date()
            records[i].result = .interrupted
            for j in records[i].actions.indices where records[i].actions[j].outcome == .notSent {
                // A crash between sending and journaling cannot be classified as notSent.
                records[i].actions[j].outcome = .interrupted
            }
        }
        try save()
    }

    func start(provider: String, model: String) throws {
        guard currentID == nil else { throw LocalFailure("別の依頼が実行中です") }
        let record = RunRecord(id: UUID(), provider: provider, model: model, started: Date())
        records.insert(record, at: 0)
        records = Array(records.prefix(50))
        try save()
        currentID = record.id
    }

    func beforeInput(kind: String) throws -> UUID {
        guard let i = records.firstIndex(where: { $0.id == currentID }) else { throw LocalFailure("依頼が停止しています") }
        let action = RecordedAction(id: UUID(), kind: kind, started: Date(), outcome: .notSent)
        records[i].actions.append(action)
        try save()
        return action.id
    }

    func afterInput(_ id: UUID, outcome: ActionOutcome) throws {
        guard let i = records.firstIndex(where: { $0.id == currentID }),
              let j = records[i].actions.firstIndex(where: { $0.id == id }) else { return }
        records[i].actions[j].outcome = outcome
        try save()
    }

    func finish(_ result: TaskResult) throws {
        guard let i = records.firstIndex(where: { $0.id == currentID }) else { return }
        for j in records[i].actions.indices where records[i].actions[j].outcome == .notSent {
            records[i].actions[j].outcome = .interrupted
        }
        records[i].result = result
        records[i].ended = Date()
        currentID = nil
        try save()
    }

    func clear() throws {
        guard currentID == nil else { throw LocalFailure("停止してから履歴を消してください") }
        records.removeAll(); try save()
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: url, options: .atomic)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}

enum SigningProfile {
    /// The provisioning profile is CMS-wrapped. Read only its bounded XML property list.
    static func expiration(in data: Data) -> Date? {
        guard data.count <= 4_000_000,
              let begin = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: begin.lowerBound..<data.endIndex),
              let root = try? PropertyListSerialization.propertyList(from: data[begin.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return root["ExpirationDate"] as? Date
    }
}

/// This is an app limit, independent of whether iOS still permits background execution.
struct RunBudget {
    let deadline: ContinuousClock.Instant
    init(seconds: Int) { deadline = .now + .seconds(seconds) }
    var expired: Bool { ContinuousClock.now >= deadline }
    var remaining: Int {
        let value = ContinuousClock.now.duration(to: deadline)
        guard value > .zero else { return 0 }
        return Int(value.components.seconds) + (value.components.attoseconds > 0 ? 1 : 0)
    }
}
