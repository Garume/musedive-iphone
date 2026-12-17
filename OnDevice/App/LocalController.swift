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

enum LocalEvent: Equatable {
    case input(PhoneInputEvent)
    case home, search, enter, delete, space, tab, escape, selectAll
    case paste(String)
}

@MainActor protocol LocalHost: AnyObject {
    var context: LocalContext? { get }
    var size: LocalInput { get }
    var clipboard: Bool { get }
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
        do {
            let run = LocalRun(host: host, token: token, deadline: .now + .seconds(command == "phone.run" ? 110 : 26))
            let result = try await run.execute(command, p)
            try run.check()
            return ["ok": true, "payload": result]
        } catch {
            let detail = (error as? LocalFailure)?.message ?? "Control interrupted or delivery uncertain"
            return ["ok": false, "error": detail + ". Inspect the screen before retrying."]
        }
    }
}

@MainActor private struct LocalRun {
    typealias JSON = [String: Any]
    let host: any LocalHost
    let token: LocalContext
    let deadline: ContinuousClock.Instant

    var valid: Bool { host.context == token && !Task.isCancelled && ContinuousClock.now < deadline }
    func check() throws {
        guard valid else { throw LocalFailure("Session, screen or deadline changed") }
    }

    func execute(_ command: String, _ p: JSON) async throws -> JSON {
        try check()
        switch command {
        case "device.health":
            return ["backend": "cell-use", "ready": true, "width": host.size.width, "height": host.size.height]
        case "phone.screen", "camera.capture":
            let camera = command == "camera.capture"
            let include = camera || (p["include_image"] as? Bool ?? true)
            let upload = !camera && (p["upload"] as? Bool ?? true)
            let (labels, jpeg) = try await host.read(after: nil, image: include || upload, ocr: !camera, for: token)
            try check()
            var data = camera ? [:] : payload(labels)
            if let jpeg {
                if include { data["format"] = "jpeg-base64"; data["data_base64"] = jpeg.base64EncodedString() }
                let path = "gadget-data/iphone-screen.jpg"
                if upload, await host.upload(jpeg, path: path) { data["vm_image_path"] = path }
            }
            return data
        case "phone.tap":
            guard p["long_press_ms"] == nil else { throw LocalFailure("Long press unavailable") }
            let target = try await target(p)
            try await deliver(target)
            if p["double"] as? Bool == true {
                try await Task.sleep(for: .milliseconds(90))
                try await deliver(target)
            }
        case "phone.swipe": try await deliver(host.size.swipe(p))
        case "phone.home": try await send(.home)
        case "phone.back": try await back()
        case "phone.open": try await open([p["name"] as? String ?? ""])
        case "phone.key":
            let keys: [String: LocalEvent] = ["enter": .enter, "backspace": .delete, "space": .space,
                                               "tab": .tab, "esc": .escape, "cmd+a": .selectAll]
            guard let key = keys[p["key"] as? String ?? ""] else { throw LocalFailure("Unsupported key") }
            try await send(key)
        case "phone.type":
            guard p["enter"] as? Bool != true, p["clear"] as? Bool != true else {
                throw LocalFailure("Use separate key commands and verify the field first")
            }
            let text = try LocalInput.text(p["text"] as? String ?? "", clipboard: host.clipboard)
            if p["x"] != nil || p["y"] != nil || p["label"] != nil {
                try await deliver(target(p))
                try await settle()
            }
            try await type(text)
        case "phone.run":
            guard let plan = try? PlanText.parse(p["plan"] as? String ?? "") else { throw LocalFailure("Invalid plan") }
            for step in plan.steps {
                try check()
                switch step {
                case .home: try await send(.home)
                case .open(let names): try await open(names)
                case .tap(let labels): try await deliver(labelTarget(labels, exact: true))
                case .see(let labels): _ = try await labelTarget(labels, exact: true)
                case .back: try await back()
                case .scroll(let direction): try await deliver(host.size.swipe(["direction": direction.rawValue]))
                case .wait(let seconds): try await Task.sleep(for: .seconds(seconds))
                case .type(let text): try await type(LocalInput.text(text, clipboard: false))
                case .enter: try await send(.enter)
                }
                try await settle()
            }
        default: throw LocalFailure("Unsupported command")
        }
        try await settle()
        let (labels, _) = try await host.read(after: nil, image: false, ocr: true, for: token)
        var result = payload(labels)
        result["accepted"] = true
        if command == "phone.type" { result["committed"] = false }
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

    func target(_ p: JSON) async throws -> PhoneAction {
        if let name = p["label"] as? String { return try await labelTarget([name], index: p["index"]) }
        let (x, y) = try host.size.point(p)
        return .tap(x: x, y: y)
    }

    func labelTarget(_ names: [String], index: Any? = nil, exact: Bool = false) async throws -> PhoneAction {
        try check()
        let (labels, _) = try await host.read(after: nil, image: false, ocr: true, for: token)
        let r = try LocalInput.find(labels, names: names, index: index, exact: exact).rect
        return .tap(x: r.midX, y: r.midY)
    }

    func send(_ event: LocalEvent) async throws {
        try check()
        try await host.emit(event, for: token)
    }

    func deliver(_ action: PhoneAction) async throws {
        try check()
        try await PhoneInputDelivery.deliver(action, contextIsValid: { valid }, send: { event in
            try await host.emit(.input(event), for: token)
        })
    }

    func type(_ text: LocalInput.Text) async throws {
        switch text {
        case .keys(let chunks): for chunk in chunks { try await deliver(.typeText(chunk)) }
        case .paste(let s): try await send(.paste(s))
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
        guard let name = names.first, !LocalInput.fold(name).isEmpty else { throw LocalFailure("Missing app name") }
        let query = try LocalInput.text(PlanText.searchQuery(for: names) ?? name, clipboard: host.clipboard)
        try await send(.home)
        try await settle()
        try await send(.search)
        try await settle()
        try await type(query)
        try await settle()
        try await deliver(labelTarget(names, exact: true))
    }

    func back() async throws {
        try await deliver(.swipe(fromX: 0.001, fromY: 0.5, toX: 0.82, toY: 0.5, duration: 0.36))
    }
}
