import Foundation

@MainActor enum V2Tests {
    static func run() async throws -> Int {
        var count = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, reason); count += 1 }
        let signing = DeveloperPreparationDiagnostic(rawValue: 6 | (12 << 8))
        check(signing.failureMessage.contains("Apple からの署名の取得"), "signing failure preserves its operation")
        check(signing.failureMessage.contains("D6-E12-S0-O0"), "numeric diagnostic is stable")
        let transfer = DeveloperPreparationDiagnostic(rawValue: 8 | (1 << 8) | (54 << 32))
        check(transfer.failureMessage.contains("iPhone への転送・導入"), "transfer failure is distinct from signing")
        check(transfer.osCode == 54, "OS error survives the C boundary")
        let verification = DeveloperPreparationDiagnostic(rawValue: 9 | (109 << 8))
        check(verification.failureMessage.contains("導入結果の確認") && verification.failureMessage.contains("制限時間"), "verification timeout is not reported as transfer failure")
        let closed = DeveloperPreparationDiagnostic(rawValue: 6 | (1 << 8) | (1 << 48))
        check(closed.failureMessage.contains("D6-E1-S0-O0-I1") && closed.failureMessage.contains("受信が途中"), "unexpected EOF survives without a raw OS code")
        let invalid = DeveloperPreparationDiagnostic(rawValue: 6 | (1 << 8) | (2 << 48))
        check(invalid.failureMessage.contains("通信データの検証"), "invalid data is distinct from a closed response")
        let issuer = DeveloperPreparationDiagnostic(rawValue: 6 | (1 << 8) | (1001 << 16) | (2 << 48))
        check(issuer.failureMessage.contains("証明書の発行元") && issuer.failureMessage.contains("D6-E1-S1001-O0-I2"), "unknown issuer has its own numeric diagnostic")
        let expired = DeveloperPreparationDiagnostic(rawValue: 6 | (1 << 8) | (1002 << 16) | (2 << 48))
        check(expired.failureMessage.contains("有効期限"), "expired certificate is distinct from unknown issuer")
        let hostname = DeveloperPreparationDiagnostic(rawValue: 6 | (3 << 8) | (1004 << 16))
        check(hostname.failureMessage.contains("接続先"), "direct TLS errors retain hostname classification without exposing names")
        let host = SimulatedHost()
        let control = LocalController(host)
        host.deny = true
        let denied = await control.invoke("phone.type", ["text": "secret-not-for-history"])
        check(denied["ok"] as? Bool == false && host.events.isEmpty, "denied actions send no events")
        host.deny = false
        host.labelsAfterInput = [LocalLabel(text: "2", rect: CGRect(x: 0.2, y: 0.3, width: 0.5, height: 0.1))]
        let verified = await control.invoke("phone.home", ["expect_text": "2"])
        check((verified["payload"] as? [String: Any])?["outcome"] as? String == "verified", "new expected visible text verifies the last input")
        let existing = await control.invoke("phone.home", ["expect_text": "2"])
        check((existing["payload"] as? [String: Any])?["outcome"] as? String == "sentUnverified", "pre-existing text cannot prove an effect")
        check(host.outcomes.contains(.verified), "verified result enters the shared journal boundary")
        let before = host.events.count
        _ = await control.invoke("phone.home", ["expect_text": true])
        check(host.events.count == before, "invalid expectations rejected before input")
        let dangerous = [LocalLabel(text: "削除", rect: CGRect(x: 0, y: 0, width: 1, height: 1))]
        check(ActionPolicy.review(.tap(x: 0.5, y: 0.5), labels: dangerous) != nil, "delete requires review")
        check(ActionPolicy.review(.tap(x: 0.5, y: 0.5), labels: []) == nil, "ordinary icon navigation uses the task grant")
        check(ActionPolicy.review(.write("test"), labels: []) == nil, "ordinary drafting uses the task grant")
        check(ActionPolicy.review(.key("enter"), labels: []) != nil, "submit key requires review")
        check(ActionPolicy.review(.navigation, labels: dangerous) == nil, "scrolling is not blocked by incidental text")
        let approved = ApprovalGate()
        let id = UUID()
        let pending = Task { await approved.wait(id: id) }
        while approved.pendingID == nil { await Task.yield() }
        approved.resolve(id: UUID(), allowed: true)
        check(approved.pendingID == id, "another action cannot consume approval")
        approved.resolve(id: id, allowed: true)
        check(await pending.value, "explicit one-shot approval")
        approved.resolve(id: id, allowed: true)
        check(approved.pendingID == nil, "approval cannot be reused")
        let cancelled = Task { await approved.wait(id: UUID()) }
        while approved.pendingID == nil { await Task.yield() }
        cancelled.cancel()
        check(await cancelled.value == false, "cancellation drains the approval continuation")
        let instant = Task { await approved.wait(id: UUID()) }
        instant.cancel()
        check(await instant.value == false, "pre-cancelled approval never waits")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runs.json")
        let history = try RunHistory(url: file)
        try history.start(provider: "GPT", model: "fixture")
        let action = try history.beforeInput(kind: "type")
        check(history.records[0].actions[0].outcome == .notSent, "write-ahead record exists")
        let recovered = try RunHistory(url: file)
        check(recovered.records[0].result == .interrupted && recovered.currentID == nil, "unfinished task is terminal on next launch")
        check(recovered.records[0].actions[0].outcome == .interrupted, "send/journal crash gap stays uncertain")
        try history.afterInput(action, outcome: .sentUnverified)
        try history.finish(.partial)
        check(history.records[0].result == .partial, "partial result persists")
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        check(!text.contains("secret-not-for-history") && !text.contains("image") && !text.contains("token"), "journal omits payloads and credentials")
        let reloaded = try RunHistory(url: file)
        check(reloaded.records[0].actions[0].outcome == .sentUnverified, "unverified effect is retained")
        try reloaded.clear()
        check(try RunHistory(url: file).records.isEmpty, "history deletion persists")
        try Data("corrupt".utf8).write(to: file)
        check((try? RunHistory(url: file)) == nil, "corrupt journal blocks startup instead of replaying input")
        let longText = String(repeating: "x", count: 65)
        let typingHost = SimulatedHost()
        let typed = await LocalController(typingHost).invoke("phone.type", ["text": longText])
        check(typed["ok"] as? Bool == true && typingHost.approvals == [.write(longText)], "one confirmation covers one complete typed value across transport chunks")
        check(RunBudget(seconds: 0).remaining == 0 && RunBudget(seconds: 120).remaining <= 120, "remaining time uses the deadline after suspension")
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = try PropertyListSerialization.data(fromPropertyList: ["ExpirationDate": expiry], format: .xml, options: 0)
        let cms = Data([0x30, 0x82, 0x00]) + profile + Data([0xff, 0x00])
        check(SigningProfile.expiration(in: cms) == expiry, "CMS-wrapped profile expiration")
        check(SigningProfile.expiration(in: Data("no plist".utf8)) == nil, "missing expiration is unknown")
        check(SigningProfile.expiration(in: Data(profile.dropLast(10))) == nil, "truncated profile is unknown")
        check(RunBudget(seconds: 0).expired && !RunBudget(seconds: 120).expired, "finite app budget is independent of an OS lease")
        check(try DirectAction.parse(#"{"action":"tap","x":500,"y":250,"expect_text":"2"}"#) == .expecting(.tap(0.5, 0.25), "2"), "GPT expected result is typed")
        check((try? DirectAction.parse(#"{"action":"done","message":"ok","expect_text":"2"}"#)) == nil, "model completion alone is not verified input")
        return count
    }
}
