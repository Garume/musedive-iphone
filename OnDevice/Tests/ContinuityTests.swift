import Foundation
import CellUse
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@MainActor enum ContinuityTests {
    static func run() async throws -> Int {
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, reason); checks += 1 }
        var recovery = ConnectionRecovery()
        check(recovery.delay(for: .idle) == nil, "explicitly disabled sessions cannot reconnect")
        recovery.enabled = true
        for state: PhoneConnectionState in [.startingTunnel, .connecting, .checkingReadiness, .ready, .stopping] {
            check(!ConnectionRecovery.canReconnect(state) && recovery.delay(for: state) == nil,
                  "request and delayed retry never replace an in-flight session")
        }
        check(recovery.delay(for: .needsAction(.connectionLost)) == 1, "lost transport recovers")
        check(recovery.delay(for: .needsAction(.connectionLost)) == 2, "recovery backs off")
        for state: PhoneConnectionState in [.ready, .pairingRequired, .pairing(code: nil), .needsAction(.prepareServices), .needsAction(.unlockPhone), .needsAction(.anotherSession)] {
            check(recovery.delay(for: state) == nil, "recovery cannot pair, install, unlock or steal another session")
        }
        recovery.ready()
        check(recovery.delay(for: .needsAction(.connectionLost)) == 1, "successful recovery resets backoff")
        recovery.enabled = false
        check(recovery.delay(for: .needsAction(.connectionLost)) == nil, "stop prevents later retries")

        let pixels = [UInt8](repeating: 128, count: ScreenEvidence.width * ScreenEvidence.height)
        let original = ScreenEvidence(pixels: pixels)
        var clock = pixels; clock[5 * ScreenEvidence.width + 20] = 255
        check(original.matches(ScreenEvidence(pixels: clock)), "clock changes do not invalidate an approval")
        var target = pixels; target[96 * ScreenEvidence.width + 48] = 255
        check(!original.matches(ScreenEvidence(pixels: target), target: (0.5, 0.5)), "a tiny target change rejects approval even below the global threshold")
        check(!original.matches(ScreenEvidence(pixels: [UInt8](repeating: 0, count: pixels.count))), "another screen is rejected")
        check(!original.matches(ScreenEvidence(pixels: [])), "invalid images cannot approve")
        #if canImport(CoreGraphics)
        var oriented = pixels
        for i in 0..<(ScreenEvidence.width * 30) { oriented[i] = 10 }
        let data = Data(oriented)
        let provider = CGDataProvider(data: data as CFData)!
        let image = CGImage(width: ScreenEvidence.width, height: ScreenEvidence.height, bitsPerComponent: 8, bitsPerPixel: 8,
                            bytesPerRow: ScreenEvidence.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        check(ScreenEvidence(image: image)?.pixels == oriented, "sampled target coordinates keep the image's top-left row order")
        #endif

        for label in ["送信", "購入する", "削除", "Delete", "Send", "Pay", "許可"] {
            check(ActionPolicy.review(.tap(x: 0.5, y: 0.5), labels: [LocalLabel(text: label, rect: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2))]) != nil, "consequential target requires approval")
        }
        check(ActionPolicy.review(.tap(x: 0.1, y: 0.1), labels: [LocalLabel(text: "削除", rect: CGRect(x: 0.7, y: 0.7, width: 0.2, height: 0.2))]) == nil, "incidental delete text does not block unrelated navigation")
        check(ActionPolicy.manualOnly(.write("example"), labels: [LocalLabel(text: "Password", rect: .zero)]), "authentication input is handed to the person")
        check(ActionPolicy.review(.reviewed(.tap(x: 0.5, y: 0.5), "Send this draft to the selected recipient"), labels: []) != nil, "icon-only sensitive action retains model-requested confirmation")
        check(try DirectAction.parse(#"{"action":"open","name":"メモ"}"#) == .open("メモ"), "app launch is exposed to GPT")
        check(try DirectAction.parse(#"{"action":"key","key":"enter"}"#) == .key("enter"), "Enter is exposed to GPT")
        check(try DirectAction.parse(#"{"action":"type","text":"Title\nMilk\nEggs"}"#) == .type("Title\nMilk\nEggs"), "multiline drafts are supported")
        check((try? DirectAction.parse(#"{"action":"key","key":"power"}"#)) == nil, "unknown key never reaches the phone")
        check((try? DirectAction.parse(#"{"action":"tap","x":1,"y":1,"confirmation":true}"#)) == nil, "invalid confirmation is rejected")

        check(BuiltinApp(names: ["計算機"]) == .calculator && BuiltinApp(names: ["電卓"]) == .calculator, "Japanese Calculator names")
        check(BuiltinApp(names: ["Notes"]) == .notes && BuiltinApp(names: ["My Notes"]) == nil, "only exact built-in aliases")
        let phone = WorkflowPhone()
        let transport = phone.context!.generation
        let controller = LocalController(phone)
        func run(_ actions: [DirectAction]) async throws -> String {
            phone.context = LocalContext(grant: UUID(), generation: transport, pixelsWide: 1170, pixelsHigh: 2532)
            var index = 0
            return try await DirectAgent.run(goal: "fixture task", size: phone.size, capture: { Data([1, 2]) },
                decide: { _, _, _ in defer { index += 1 }; return actions[index] }, unchanged: { _ in true },
                invoke: { await controller.invoke($0, $1) })
        }
        let first = try await run([.open("メモ"), .tapLabel("新規メモ"), .type("テスト\n牛乳\n卵"), .finish("メモを作成")])
        check(first == "メモを作成" && phone.note == "テスト\n牛乳\n卵", "agent → controller → events creates a multiline Japanese note")
        phone.clipboard = false
        let second = try await run([.open("電卓"), .tapLabel("1"), .tapLabel("2"), .tapLabel("×"), .tapLabel("3"), .tapLabel("="), .finish("36")])
        check(second == "36" && phone.calculator == "12×3=", "a second task operates on the same transport")
        check(phone.context?.generation == transport && phone.reviews == 0, "routine tasks need no reconnect or per-action review")
        phone.rejectConfirmation = true
        let before = phone.events.count
        let rejected = await controller.invoke("phone.tap", ["x": 100, "y": 100, "confirmation": "送信します"])
        check(rejected["ok"] as? Bool == false && phone.events.count == before, "refused confirmation sends no input")

        let uncertain = SimulatedHost()
        uncertain.disconnectOnInput = true
        var decisions = 0
        let interrupted = try? await DirectAgent.run(goal: "type once", size: uncertain.size, capture: { Data([1]) },
            decide: { _, _, _ in decisions += 1; return .type("abc") }, unchanged: { _ in true },
            invoke: { await LocalController(uncertain).invoke($0, $1) })
        check(interrupted == nil && decisions == 1, "uncertain delivery stops the agent without a retry")
        check(uncertain.events.filter { if case .input(.character) = $0 { return true }; return false }.count == 1, "partially sent text is not replayed")
        var progress = 0
        let repeated = try await DirectAgent.run(goal: "three identical digits", size: phone.size,
            capture: { Data([UInt8(progress)]) },
            decide: { _, _, _ in progress < 3 ? .tap(0.5, 0.5) : .finish("111") },
            unchanged: { _ in true }, invoke: { _, _ in progress += 1; return ["ok": true] })
        check(progress == 3 && repeated == "111", "repeated taps are allowed when each one changes the screen")
        var observed = 0, delivered = 0
        let refreshed = try await DirectAgent.run(goal: "wait for changed screen", size: phone.size,
            capture: { Data([1]) }, decide: { _, _, _ in observed += 1; return delivered > 0 ? .finish("ok") : .home },
            unchanged: { _ in observed > 1 }, invoke: { _, _ in delivered += 1; return ["ok": true] })
        check(refreshed == "ok" && delivered == 1 && observed == 3, "screen change triggers a new decision without replaying input")
        return checks
    }
}

/// Stateful phone fixture: the same controller and input delivery used by the app drive it.
@MainActor private final class WorkflowPhone: LocalHost {
    var context: LocalContext? = LocalContext(grant: UUID(), generation: UUID(), pixelsWide: 1170, pixelsHigh: 2532)
    let size = LocalInput(width: 390, height: 844)
    var clipboard = true
    var screen = "home", query = "", note = "", calculator = ""
    var events = [LocalEvent]()
    var reviews = 0, rejectConfirmation = false
    var labels: [LocalLabel] {
        let values: [String]
        switch screen {
        case "search": values = query.isEmpty ? ["検索"] : [query == "Notes" ? "メモ" : query == "Calculator" ? "電卓" : query]
        case "notes": values = ["新規メモ"]
        case "edit": values = [note.isEmpty ? "本文" : note]
        case "calculator": values = ["1", "2", "×", "3", "="]
        default: values = ["ホーム"]
        }
        return values.enumerated().map { i, value in LocalLabel(text: value, rect: CGRect(x: 0.1, y: 0.2 + Double(i) * 0.12, width: 0.4, height: 0.08)) }
    }
    func authorize(_ intent: ActionIntent, for token: LocalContext) async throws {
        if ActionPolicy.review(intent, labels: labels) != nil {
            reviews += 1
            if rejectConfirmation { throw UserHandoff("Not allowed") }
        }
    }
    func beforeInput(_ intent: ActionIntent) throws -> UUID { UUID() }
    func afterInput(_ id: UUID, outcome: ActionOutcome) throws {}
    func inputUncertain(for token: LocalContext) { if token == context { context = nil } }
    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        events.append(event)
        switch event {
        case .launch(.calculator): screen = "calculator"
        case .launch(.notes): screen = "notes"
        case .home: screen = "home"
        case .search: screen = "search"; query = ""
        case .input(.character(let c)):
            if screen == "search" { query.append(c) } else if screen == "edit" { note.append(c) }
        case .paste(let value):
            if screen == "search" { query += value } else if screen == "edit" { note += value }
        case .input(.tap(let x, let y)):
            let hit = labels.first { $0.rect.contains(CGPoint(x: x, y: y)) }?.text
            if screen == "search", hit == "メモ" { screen = "notes" }
            else if screen == "search", hit == "電卓" { screen = "calculator" }
            else if screen == "notes", hit == "新規メモ" { screen = "edit" }
            else if screen == "calculator", let hit { calculator += hit }
        default: break
        }
    }
    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext) async throws -> ([LocalLabel], Data?) { (ocr ? labels : [], image ? Data([1, 2]) : nil) }
    func upload(_ data: Data, path: String) async -> Bool { true }
}
