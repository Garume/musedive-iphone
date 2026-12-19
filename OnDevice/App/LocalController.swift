import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import CellUse

/// Platform boundary. A command is bound to one grant, transport generation and image size.
struct LocalContext: Equatable {
    let grant: UUID
    let generation: UUID
    let pixelsWide: Int
    let pixelsHigh: Int
}

enum BuiltinApp: Int32 {
    case calculator = 1, notes = 2
    init?(names: [String]) {
        guard let first = names.first else { return nil }
        let variants = LocalAppNames.variants(first).map(LocalInput.fold)
        if variants.contains("calculator") { self = .calculator }
        else if variants.contains("notes") { self = .notes }
        else { return nil }
    }
}

enum LocalEvent: Equatable {
    case launch(BuiltinApp)
    case input(PhoneInputEvent)
    case home, search, enter, delete, space, tab, escape, selectAll
    case paste(String)
}

@MainActor protocol LocalHost: AnyObject {
    var context: LocalContext? { get }
    var size: LocalInput { get }
    var clipboard: Bool { get }
    func authorize(_ intent: ActionIntent, for context: LocalContext) async throws
    func inputUncertain(for context: LocalContext)
    func beforeInput(_ intent: ActionIntent) throws -> UUID
    func afterInput(_ id: UUID, outcome: ActionOutcome) throws
    func emit(_ event: LocalEvent, for context: LocalContext) async throws
    func read(after: Date?, image: Bool, ocr: Bool, for context: LocalContext) async throws -> ([LocalLabel], Data?)
    func upload(_ data: Data, path: String) async -> Bool
}

@MainActor final class LocalController {
    typealias JSON = [String: Any]
    let gate = CommandGate()
    private weak var host: (any LocalHost)?
    init(_ host: any LocalHost) { self.host = host }

    func invoke(_ command: String, _ p: JSON) async -> JSON {
        guard let host, let token = host.context else { return ["ok": false, "error": "Local control inactive"] }
        let ticket = gate.reserve(limit: .seconds(3))
        guard await gate.enter(ticket) else { return ["ok": false, "error": "Busy or disconnected"] }
        defer { gate.leave() }
        let run = ActionExecutor(host: host, token: token, deadline: .now + .seconds(110))
        do {
            let parsed = try ActionCommand.parse(command, p, size: host.size, clipboard: host.clipboard)
            if let raw = p["confirmation"] {
                guard let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.count <= 500 else { throw LocalFailure("Invalid confirmation") }
                run.confirmation = text
            }
            let expected = p["expect_text"] as? String
            if p["expect_text"] != nil && (expected == nil || expected!.isEmpty || expected!.count > 200) {
                throw LocalFailure("Invalid expected text")
            }
            let result = try await run.execute(parsed, expected: expected)
            try run.check()
            return ["ok": true, "payload": result]
        } catch {
            if run.sentInput { host.inputUncertain(for: token) }
            let detail = (error as? UserHandoff)?.message ?? (error as? LocalFailure)?.message ?? "Control interrupted or delivery uncertain"
            return ["ok": false, "code": error is UserHandoff ? "needs_user" : "interrupted",
                    "outcome": run.sentInput ? "interrupted" : "notSent",
                    "error": detail + ". Inspect the screen before retrying."]
        }
    }
}

@MainActor private final class ActionExecutor {
    typealias JSON = [String: Any]
    let host: any LocalHost
    let token: LocalContext
    let deadline: ContinuousClock.Instant
    private var sentIDs: [UUID] = []
    var confirmation: String?
    var sentInput: Bool { !sentIDs.isEmpty }
    init(host: any LocalHost, token: LocalContext, deadline: ContinuousClock.Instant) {
        self.host = host; self.token = token; self.deadline = deadline
    }

    var valid: Bool { host.context == token && !Task.isCancelled && ContinuousClock.now < deadline }
    func check() throws {
        guard valid else { throw LocalFailure("Session, screen or deadline changed") }
    }

    func authorize(_ intent: ActionIntent) async throws {
        let reviewed = confirmation.map { ActionIntent.reviewed(intent, $0) } ?? intent
        try await host.authorize(reviewed, for: token)
        confirmation = nil
    }

    func execute(_ command: ActionCommand, expected: String?) async throws -> JSON {
        try check()
        let before = expected == nil ? [] : try await host.read(after: nil, image: false, ocr: true, for: token).0
        try check()
        switch command {
        case .health:
            return ["backend": "cell-use", "ready": true, "width": host.size.width, "height": host.size.height]
        case .screen(let include, let upload, let camera):
            let (labels, jpeg) = try await host.read(after: nil, image: include || upload, ocr: !camera, for: token)
            try check()
            var data = camera ? [:] : payload(labels)
            if let jpeg {
                if include { data["format"] = "jpeg-base64"; data["data_base64"] = jpeg.base64EncodedString() }
                let path = "gadget-data/iphone-screen.jpg"
                if upload, await host.upload(jpeg, path: path) { data["vm_image_path"] = path }
            }
            return data
        case .tap(let requested, let twice):
            let target = try await target(requested)
            try await deliver(target, count: twice ? 2 : 1)
        case .swipe(let action): try await deliver(action)
        case .home: try await send(.home)
        case .back: try await back()
        case .open(let name): try await open(LocalAppNames.variants(name))
        case .key(let key): try await send(key)
        case .type(let text, let position):
            if let position { try await deliver(target(position)) }
            try await type(text)
        case .plan(let steps):
            for step in steps {
                try check()
                switch step {
                case .home: try await send(.home)
                case .open(let names): try await open(names.flatMap(LocalAppNames.variants))
                case .tap(let labels): try await deliver(labelTarget(labels, exact: true))
                case .see(let labels): _ = try await labelTarget(labels, exact: true)
                case .back: try await back()
                case .scroll(let direction): try await deliver(host.size.swipe(["direction": direction.rawValue]))
                case .wait(let seconds): try await Task.sleep(for: .seconds(seconds))
                case .type(let text): try await type(LocalInput.text(text, clipboard: host.clipboard))
                case .enter: try await send(.enter)
                }
                try await settle()
            }
        }
        try await settle()
        let (labels, _) = try await host.read(after: nil, image: false, ocr: true, for: token)
        var result = payload(labels)
        result["accepted"] = true
        var outcome: ActionOutcome = sentIDs.isEmpty ? .notSent : .sentUnverified
        if let expected, let id = sentIDs.last,
           !before.contains(where: { LocalInput.fold($0.text) == LocalInput.fold(expected) }),
           labels.filter({ LocalInput.fold($0.text) == LocalInput.fold(expected) }).count == 1 {
            outcome = .verified
            try host.afterInput(id, outcome: .verified)
            result["verified_text"] = expected
        }
        result["outcome"] = outcome.rawValue
        if case .type = command { result["committed"] = false }
        return result
    }

    func payload(_ labels: [LocalLabel]) -> JSON {
        let w = host.size.width, h = host.size.height
        let texts: [JSON] = labels.map { item in
            let r = item.rect
            return ["text": item.text, "x": r.midX * w, "y": r.midY * h, "w": r.width * w, "h": r.height * h]
        }
        return ["texts": texts, "width": w, "height": h]
    }

    func target(_ target: ActionCommand.Target) async throws -> PhoneAction {
        switch target {
        case .point(let x, let y): return .tap(x: x, y: y)
        case .label(let text, let index): return try await labelTarget([text], index: index)
        }
    }

    func labelTarget(_ names: [String], index: Any? = nil, exact: Bool = false) async throws -> PhoneAction {
        try check()
        let (labels, _) = try await host.read(after: nil, image: false, ocr: true, for: token)
        let r = try LocalInput.find(labels, names: names, index: index, exact: exact).rect
        return .tap(x: r.midX, y: r.midY)
    }

    func send(_ event: LocalEvent) async throws {
        try check()
        let intent: ActionIntent
        switch event {
        case .paste(let text): intent = .write(text)
        case .enter: intent = .key("enter")
        case .delete: intent = .key("backspace")
        case .selectAll: intent = .key("select all")
        case .space: intent = .key("space")
        default: intent = .navigation
        }
        try await authorize(intent)
        try check()
        let id = try host.beforeInput(intent)
        sentIDs.append(id)
        do {
            try await host.emit(event, for: token)
            try await settle()
            try host.afterInput(id, outcome: .sentUnverified)
        } catch {
            try? host.afterInput(id, outcome: .interrupted)
            throw error
        }
    }

    func deliver(_ action: PhoneAction, count: Int = 1) async throws {
        try check()
        let intent: ActionIntent
        switch action {
        case .tap(let x, let y): intent = .tap(x: x, y: y, count: count)
        case .typeText(let text): intent = .write(text)
        default: intent = .navigation
        }
        try await authorize(intent)
        try check()
        let id = try host.beforeInput(intent)
        sentIDs.append(id)
        do {
            for index in 0..<count {
                if index > 0 { try await Task.sleep(for: .milliseconds(90)) }
                try await PhoneInputDelivery.deliver(action, contextIsValid: { self.valid }, send: { event in
                    try await self.host.emit(.input(event), for: self.token)
                })
            }
            try await settle()
            try host.afterInput(id, outcome: .sentUnverified)
        } catch {
            try? host.afterInput(id, outcome: .interrupted)
            throw error
        }
    }

    func type(_ text: LocalInput.Text) async throws {
        let value: String
        switch text { case .keys(let chunks): value = chunks.joined(); case .paste(let string): value = string }
        let intent = ActionIntent.write(value)
        try await authorize(intent)
        try check()
        let id = try host.beforeInput(intent)
        sentIDs.append(id)
        do {
            switch text {
            case .keys(let chunks):
                for chunk in chunks {
                    try await PhoneInputDelivery.deliver(.typeText(chunk), contextIsValid: { self.valid }, send: { event in
                        try await self.host.emit(.input(event), for: self.token)
                    })
                }
            case .paste(let value): try await host.emit(.paste(value), for: token)
            }
            try await settle()
            try host.afterInput(id, outcome: .sentUnverified)
        } catch {
            try? host.afterInput(id, outcome: .interrupted)
            throw error
        }
    }

    func settle() async throws {
        try check()
        let since = Date().addingTimeInterval(0.35)
        try await Task.sleep(for: .milliseconds(360))
        try check()
        _ = try await host.read(after: since, image: false, ocr: false, for: token)
        try check()
    }

    func open(_ names: [String]) async throws {
        if let app = BuiltinApp(names: names) {
            try await send(.launch(app))
            return
        }
        let query = try LocalAppNames.query(names, clipboard: host.clipboard)
        // send and type each wait for a fresh post-input frame.
        try await send(.home)
        try await send(.search)
        try await type(query)
        let until = ContinuousClock.now + .seconds(4)
        while true {
            try check()
            let (labels, _) = try await host.read(after: nil, image: false, ocr: true, for: token)
            let hits = labels.filter { label in names.map(LocalInput.fold).contains(LocalInput.fold(label.text)) }
            if hits.count > 1 { throw UserHandoff("同じ名前のアプリが複数あります。対象アプリを開いてから依頼してください。") }
            if let hit = hits.first {
                try await deliver(.tap(x: hit.rect.midX, y: hit.rect.midY))
                return
            }
            guard ContinuousClock.now < until else { throw UserHandoff("アプリを検索しましたが、名前を確認できませんでした。対象アプリを開いてから依頼してください。") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func back() async throws {
        try await deliver(.swipe(fromX: 0.001, fromY: 0.5, toX: 0.82, toY: 0.5, duration: 0.36))
    }
}
