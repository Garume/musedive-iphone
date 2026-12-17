import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import CellUse
import DeviceHubCore

@MainActor final class SimulatedHost: LocalHost {
    var context: LocalContext? = LocalContext(grant: UUID(), generation: UUID(), pixelsWide: 1170, pixelsHigh: 2532)
    var size = LocalInput(width: 390, height: 844)
    var clipboard = false
    var events = [LocalEvent]()
    var disconnectOnInput = false
    var labels = [LocalLabel(text: "設定", rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))]
    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        events.append(event)
        if disconnectOnInput { context = nil }
    }
    func read(after: Date?, image: Bool, ocr: Bool, for token: LocalContext) async throws -> ([LocalLabel], Data?) {
        (ocr ? labels : [], image ? Data([1,2]) : nil)
    }
    func upload(_ data: Data, path: String) async -> Bool { true }
}

@main enum Driver {
    @MainActor static func main() async throws {
        let host = SimulatedHost()
        let control = LocalController(host)
        let center = LocalEvent.input(.tap(x: 0.5, y: 0.5))
        var count = 0
        func check(_ ok: Bool, _ message: String) {
            precondition(ok, message)
            count += 1
        }
        func invoke(_ command: String, _ p: [String: Any], _ ok: Bool) async -> [String: Any] {
            let r = await control.invoke(command, p)
            check((r["ok"] as? Bool) == ok, "unexpected result for \(command): \(r)")
            return r["payload"] as? [String: Any] ?? [:]
        }
        let token = host.context!
        check(center.native(for: token) == .tap(.init(x:585, y:1266)), "physical pixels")
        check(LocalEvent.home.native(for: token) == .buttonTap(.home), "home button")
        check(LocalEvent.paste("例").native(for: token) == .keyTap(.character("v"), modifiers: .command), "paste shortcut")
        let screen = await invoke("phone.screen", ["upload": false, "include_image": false], true)
        check(screen["data_base64"] == nil && screen["width"] as? Double == 390, "text-only")
        let camera = await invoke("camera.capture", [:], true)
        check(camera["data_base64"] as? String == "AQI=", "image")
        for bad: Any in [true, "4", Double.nan, -1, 390, Double.infinity] as [Any] {
            _ = await invoke("phone.tap", ["x":bad, "y":42], false)
        }
        _ = await invoke("phone.type", ["text":"日本語", "label":"設定"], false)
        _ = await invoke("phone.swipe", ["direction":"oops"], false)
        _ = await invoke("phone.run", ["plan":"ADVPILOT 1; HOME; INVALID; END"], false)
        check(host.events.isEmpty, "no side effects on validation errors")
        _ = await invoke("phone.tap", ["x":195,"y":422], true)
        _ = await invoke("phone.tap", ["label":"設定"], true)
        check(host.events == [center,center], "point and OCR agree")
        host.labels.append(host.labels[0])
        _ = await invoke("phone.tap", ["label":"設定"], false)
        _ = await invoke("phone.tap", ["label":"設定","index":1], true)
        check(host.events.count == 3, "ambiguous tap")
        host.clipboard = true
        _ = await invoke("phone.type", ["text":"こんにちは"], true)
        check(host.events.last == .paste("こんにちは"), "opt-in paste")
        let chunks = try LocalInput.text(String(repeating:"x",count:33), clipboard:false)
        check(chunks == .keys([String(repeating:"x",count:32),"x"]), "cell-use chunk limit")
        _ = await invoke("phone.run", ["plan":"ADVPILOT 1; HOME; SEE 設定; END"], false)
        host.labels.removeLast()
        _ = await invoke("phone.run", ["plan":"ADVPILOT 1; HOME; SEE 設定; END"], true)
        host.events = []
        _ = await invoke("phone.swipe", ["direction":"down"], true)
        check(host.events.count == 13 && host.events.first == .input(.touch(x:0.5,y:0.68,phase:.began)), "swipe interpolation")
        host.events = []
        let inFlight = Task { @MainActor in await control.invoke("phone.type", ["text":"abcdef"]) }
        while host.events.isEmpty { await Task.yield() }
        let queued = Task { @MainActor in await control.invoke("phone.home", [:]) }
        try await Task.sleep(for: .milliseconds(15))
        host.context = LocalContext(grant: UUID(), generation: UUID(), pixelsWide: 1170, pixelsHigh: 2532)
        control.gate.expireAll()
        let old = await inFlight.value
        let waiting = await queued.value
        check(old["ok"] as? Bool == false && waiting["ok"] as? Bool == false, "old commands invalidated")
        check(!host.events.contains(.home), "no replay after reconnect")
        host.events = []
        host.disconnectOnInput = true
        _ = await invoke("phone.type", ["text":"abc"], false)
        check(host.events == [.input(.character("a")), .input(.releaseAll)], "lost connection aborts input")
        _ = await invoke("phone.tap", ["x":5,"y":7], false)
        check(host.events.count == 2, "stopped")
        print("Passed \(count) assertions with cell-use and simulated transport")
    }
}
