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
    var labelsAfterInput: [LocalLabel]?
    var labels = [LocalLabel(text: "設定", rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))]
    var approvals = [ActionIntent]()
    var deny = false
    var outcomes = [ActionOutcome]()
    func authorize(_ intent: ActionIntent, for context: LocalContext) async throws {
        approvals.append(intent)
        if deny { throw LocalFailure("Denied") }
    }
    func inputUncertain(for token: LocalContext) { if context?.grant == token.grant { context = nil } }
    func beforeInput(_ intent: ActionIntent) throws -> UUID { UUID() }
    func afterInput(_ id: UUID, outcome: ActionOutcome) throws { outcomes.append(outcome) }
    func emit(_ event: LocalEvent, for token: LocalContext) async throws {
        events.append(event)
        if let labelsAfterInput { labels = labelsAfterInput }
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
        check(host.context == nil, "uncertain plan revokes input permission")
        host.context = LocalContext(grant: UUID(), generation: UUID(), pixelsWide: 1170, pixelsHigh: 2532)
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
        check(host.context != nil, "late old failure cannot revoke a new grant")
        host.events = []
        host.disconnectOnInput = true
        _ = await invoke("phone.type", ["text":"abc"], false)
        check(host.events == [.input(.character("a")), .input(.releaseAll)], "lost connection aborts input")
        _ = await invoke("phone.tap", ["x":5,"y":7], false)
        check(host.events.count == 2, "stopped")
        let openAI = DirectClient(provider: .openAI, model: "test", key: "demo-openai")
        let claude = DirectClient(provider: .anthropic, model: "test", key: "demo-claude")
        let image = Data([1,2,3])
        let a = try openAI.request(goal: "テスト", history: [], jpeg: image)
        let b = try claude.request(goal: "テスト", history: [], jpeg: image)
        check(a.url?.host == "api.openai.com" && a.value(forHTTPHeaderField:"Authorization") == "Bearer demo-openai", "OpenAI endpoint")
        check(b.url?.host == "api.anthropic.com" && b.value(forHTTPHeaderField:"x-api-key") == "demo-claude", "Anthropic endpoint")
        check(a.value(forHTTPHeaderField:"x-api-key") == nil && b.value(forHTTPHeaderField:"Authorization") == nil, "separate keys")
        for req in [a,b] {
            let body = String(decoding: req.httpBody!, as: UTF8.self)
            check(body.contains("AQID") && !body.contains("demo-"), "input image, no key in prompt")
        }
        let muse = DirectClient(provider: .muse, model: "", key: "")
        check((try? muse.request(goal: "", history: [], jpeg: image)) == nil, "Muse never uses model endpoints")
        let tap = #"{"action":"tap","x":500,"y":250}"#
        let response = try JSONSerialization.data(withJSONObject: ["status":"completed","output":[["type":"reasoning"],["type":"message","content":[["type":"output_text","text":tap]]]]] as [String:Any])
        let claudeReply = try JSONSerialization.data(withJSONObject: ["stop_reason":"end_turn","content":[["type":"text","text":tap]]] as [String:Any])
        check(try openAI.decision(response) == .tap(0.5,0.25), "Responses parser")
        check(try claude.decision(claudeReply) == .tap(0.5,0.25), "Messages parser")
        for bad in [#"{"action":"tap","x":true,"y":2}"#, #"{"action":"tap","x":1000,"y":2}"#,
                    #"{"action":"run","plan":"HOME"}"#, #"{"action":"type","text":"hi\u0000"}"#,
                    #"{"action":"home","other":"unexpected"}"#, "not json"] {
            check((try? DirectAction.parse(bad)) == nil, "reject invalid action")
        }
        var calls = 0
        let answer = try await DirectAgent.run(goal: "demo", size: host.size, capture: { image },
            decide: { _, prior, _ in prior.isEmpty ? .tap(0.5,0.25) : .finish("完了") },
            unchanged: { _ in true }, invoke: { cmd,params in
                calls += 1
                check(cmd == "phone.tap" && params["x"] as? Double == 195 && params["y"] as? Double == 211, "normalization")
                return ["ok":true]
            })
        check(calls == 1 && answer == "完了", "one command then finish")
        let result = try? await DirectAgent.run(goal:"demo", size:host.size, capture:{ image },
            decide:{ _,_,_ in .home }, unchanged:{ _ in false }, invoke:{ _,_ in calls += 1; return ["ok":true] })
        check(result == nil && calls == 1, "reject a stale screenshot")
        count += try ChatGPTTests.run()
        count += try await V2Tests.run()
        count += try await ContinuityTests.run()
        let clientKey = Data(repeating: 7, count: 32).base64EncodedString()
        let peerKey = Data(repeating: 9, count: 32).base64EncodedString()
        check(LoopbackMode.allCases.filter { $0.usesEmbeddedServer } == [.wireGuard], "external VPNs do not start the WireGuard server")
        check(LoopbackMode(rawValue: "LocalDevVPN") == .legacy && LoopbackMode(rawValue: "WireGuard") == .wireGuard, "preserve saved VPN choice")
        check(LoopbackMode(rawValue: "Shadowrocket") == .shadowrocket && LoopbackMode.shadowrocket.connectionHelp.contains(LoopbackConfiguration.device + "/32"), "Shadowrocket uses the device route")
        let config = try LoopbackConfiguration(clientPrivateKey: clientKey, serverPublicKey: peerKey).text
        check(config.contains("PrivateKey = " + clientKey) && config.contains("PublicKey = " + peerKey), "WireGuard key roles")
        check(config.contains("AllowedIPs = 10.7.0.1/32") && !config.contains("0.0.0.0/0") && !config.contains("DNS"), "only the local device route")
        check(config.contains("Endpoint = 127.0.0.1:52677") && config.contains("Address = 10.7.1.1/32"), "on-device peer")
        check((try? LoopbackConfiguration(clientPrivateKey: clientKey + "\nDNS = 1.1.1.1", serverPublicKey: peerKey)) == nil, "reject configuration injection")
        check((try? LoopbackConfiguration(clientPrivateKey: "bad-key", serverPublicKey: peerKey)) == nil, "reject malformed configuration key")
        print("Passed \(count) assertions with cell-use, ChatGPT auth and simulated transport")
    }
}
