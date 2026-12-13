import Flutter
import FlutterPluginRegistrant
import Foundation

@MainActor
private final class Core {
    static let shared = Core()
    private let engine = FlutterEngine(name: "Conduit", project: nil, allowHeadlessExecution: true)
    private var channel: FlutterMethodChannel?
    private var waiting: [(String, ExactReply)] = []
    private var ready = false
    private var apple = AppleSession()
    weak var context: ExactModuleContext?

    func send(_ frame: String, reply: ExactReply) {
        if !ready {
            waiting.append((frame, reply))
            if channel == nil { start() }
            return
        }
        channel?.invokeMethod("rpc", arguments: frame) { response in
            guard let text = response as? String,
                  let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { return reply.fail("Core unavailable") }
            reply.send(value)
        }
    }

    private func start() {
        guard engine.run() else {
            for (_, reply) in waiting { reply.fail("Core unavailable") }
            waiting.removeAll()
            return
        }
        GeneratedPluginRegistrant.register(with: engine)
        let bridge = FlutterMethodChannel(name: "app.conduit.exact/protocol", binaryMessenger: engine.binaryMessenger)
        channel = bridge
        bridge.setMethodCallHandler { [weak self] call, result in
            guard let self else { return result(FlutterMethodNotImplemented) }
            switch call.method {
            case "appleReady":
                let scripted = context?.agent == true &&
                    ProcessInfo.processInfo.environment["CONDUIT_EXACT_TEST_APPLE"] == "scripted"
                apple.open(scripted: scripted) { [weak self] data in
                    await self?.reportApple(data)
                }
                return result(apple.ready())
            case "appleCommand":
                guard let payload = call.arguments as? [String: Any] else {
                    return result(FlutterMethodNotImplemented)
                }
                do {
                    try apple.command(payload)
                } catch {
                    return result(FlutterError(code: "invalid-command", message: nil, details: nil))
                }
            case "ready":
                guard let context else { return result(nil) }
                result(context.agent ? context.data.appendingPathComponent("conduitd").path : "")
                ready = true
                let queued = waiting
                waiting.removeAll()
                for (frame, reply) in queued { send(frame, reply: reply) }
                return
            case "changed":
                if let topic = call.arguments as? String { context?.changed(topic) }
            default:
                return result(FlutterMethodNotImplemented)
            }
            result(nil)
        }
    }

    private func reportApple(_ data: Data) {
        guard let report = try? apple.number(data),
              let bytes = try? JSONSerialization.data(withJSONObject: [
                  "method": "apple.report", "params": report,
              ]) else { return }
        channel?.invokeMethod("rpc", arguments: String(decoding: bytes, as: UTF8.self))
    }
}

final class Conduit: ExactModule {
    override func later(_ request: [String: Any], reply: ExactReply) {
        var request = request
        if request["method"] as? String == "previewImage" {
            guard var params = request["params"] as? [String: Any],
                  let root = context.file("app:/tmp/preview")?.deletingLastPathComponent()
            else { return reply.fail("No temporary storage") }
            params["localRoot"] = root.path
            request["params"] = params
        }
        if request["method"] as? String == "upload" {
            guard var params = request["params"] as? [String: Any],
                  let path = params["picked"] as? String,
                  path.hasPrefix("app:/tmp/picked/"),
                  let file = context.file(path), path == "app:/tmp/picked/" + file.lastPathComponent
            else { return reply.fail("Invalid file") }
            params["localFile"] = file.path
            request["params"] = params
        }
        guard let data = try? JSONSerialization.data(withJSONObject: request) else {
            return reply.fail("Invalid request")
        }
        let context = self.context
        Task { @MainActor in
            Core.shared.context = context
            Core.shared.send(String(decoding: data, as: UTF8.self), reply: reply)
        }
    }
}

let exactModule: ExactModule.Type = Conduit.self
