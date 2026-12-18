import Foundation
import CellUse

/// The dictionary format exists only at the AI boundary. Execution consumes validated values.
enum ActionCommand {
    enum Target {
        case point(Double, Double)
        case label(String, index: Int?)
    }
    case health
    case screen(image: Bool, upload: Bool, camera: Bool)
    case tap(Target, double: Bool)
    case swipe(PhoneAction)
    case home, back
    case open(String)
    case key(LocalEvent)
    case type(LocalInput.Text, Target?)
    case plan([PilotPlan.Step])

    static func parse(_ name: String, _ p: [String: Any], size: LocalInput, clipboard: Bool) throws -> Self {
        func target() throws -> Target {
            if let name = p["label"] as? String {
                guard !LocalInput.fold(name).isEmpty, name.count <= 200 else { throw LocalFailure("Invalid label") }
                var index: Int?
                if let raw = p["index"] {
                    let n = try LocalInput.number(raw)
                    guard n >= 0, n < 10_000, n.rounded() == n else { throw LocalFailure("Invalid index") }
                    index = Int(n)
                }
                return .label(name, index: index)
            }
            let (x, y) = try size.point(p)
            return .point(x, y)
        }
        switch name {
        case "device.health": return .health
        case "phone.screen", "camera.capture":
            let camera = name == "camera.capture"
            return .screen(image: camera || (p["include_image"] as? Bool ?? true),
                           upload: !camera && (p["upload"] as? Bool ?? true), camera: camera)
        case "phone.tap":
            guard p["long_press_ms"] == nil else { throw LocalFailure("Long press unavailable") }
            return .tap(try target(), double: p["double"] as? Bool == true)
        case "phone.swipe": return .swipe(try size.swipe(p))
        case "phone.home": return .home
        case "phone.back": return .back
        case "phone.open":
            guard let name = p["name"] as? String, !LocalInput.fold(name).isEmpty, name.count <= 100 else { throw LocalFailure("Missing app name") }
            _ = try LocalInput.text(PlanText.searchQuery(for: [name]) ?? name, clipboard: clipboard)
            return .open(name)
        case "phone.key":
            let keys: [String: LocalEvent] = ["enter": .enter, "backspace": .delete, "space": .space,
                "tab": .tab, "esc": .escape, "cmd+a": .selectAll]
            guard let key = keys[p["key"] as? String ?? ""] else { throw LocalFailure("Unsupported key") }
            return .key(key)
        case "phone.type":
            guard p["enter"] as? Bool != true, p["clear"] as? Bool != true else { throw LocalFailure("Use a separate key command") }
            let text = try LocalInput.text(p["text"] as? String ?? "", clipboard: clipboard)
            let position = p["x"] != nil || p["y"] != nil || p["label"] != nil
            return .type(text, position ? try target() : nil)
        case "phone.run":
            guard let plan = try? PlanText.parse(p["plan"] as? String ?? "") else { throw LocalFailure("Invalid plan") }
            // Validate all typeable strings before any earlier step can send input.
            for step in plan.steps {
                if case .type(let text) = step { _ = try LocalInput.text(text, clipboard: clipboard) }
            }
            return .plan(plan.steps)
        default: throw LocalFailure("Unsupported command")
        }
    }
}
