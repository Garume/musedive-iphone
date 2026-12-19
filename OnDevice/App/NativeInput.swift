import Foundation
import CellUse
import DeviceHubCore

extension LocalEvent {
    /// The caller verifies clipboard writes before delivering a paste shortcut.
    func native(for token: LocalContext) -> DeviceCommand? {
        func point(_ x: Double, _ y: Double) -> TargetPixelPoint {
            .init(x: x * Double(token.pixelsWide), y: y * Double(token.pixelsHigh))
        }
        let command: DeviceCommand
        switch self {
        case .input(.tap(let x, let y)): command = .tap(point(x, y))
        case .input(.touch(let x, let y, let phase)):
            let edge: TouchPhase = switch phase { case .began: .began; case .moved: .moved; case .ended: .ended }
            command = .touch(.init(contactID: 0, point: point(x, y), phase: edge))
        case .input(.character(let c)): command = .keyTap(.character(c), modifiers: [])
        case .input(.releaseAll): command = .releaseAllInput
        case .launch: return nil // CoreDevice service, no HID fallback.
        case .home: command = .buttonTap(.home)
        case .search: command = .keyTap(.space, modifiers: .command)
        case .space: command = .keyTap(.space, modifiers: [])
        case .enter: command = .keyTap(.return, modifiers: [])
        case .delete: command = .keyTap(.delete, modifiers: [])
        case .tab: command = .keyTap(.tab, modifiers: [])
        case .escape: command = .keyTap(.escape, modifiers: [])
        case .selectAll: command = .keyTap(.character("a"), modifiers: .command)
        case .paste: command = .keyTap(.character("v"), modifiers: .command)
        }
        return command
    }
}
