import Foundation
import Security

private enum CoreError: Error { case unavailable, invalidResponse, storage }

private func randomBytes() throws -> Data {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
        throw CoreError.storage
    }
    return Data(bytes)
}

private func storeKey(agent: Bool) throws -> Data {
    let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.conduit.exact",
        kSecAttrAccount as String: agent ? "agent-store" : "store",
    ]
    var value: CFTypeRef?
    var lookup = item
    lookup[kSecReturnData as String] = true
    let status = SecItemCopyMatching(lookup as CFDictionary, &value)
    if status == errSecSuccess, let key = value as? Data, key.count == 32 { return key }
    guard status == errSecItemNotFound else { throw CoreError.storage }
    let key = try randomBytes()
    var newItem = item
    newItem[kSecValueData as String] = key
    newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess else { throw CoreError.storage }
    return key
}

private func base64url(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private actor Core {
    private let context: ExactModuleContext
    private var process: Process?
    private var input: FileHandle?
    private var uploadEndpoint: (URL, String)?
    private var picture: ChatPreview?
    private var previewID: UUID?
    private var socket: URLSessionWebSocketTask?
    private var waiting: [Int: ExactReply] = [:]
    private var serial = 0
    private var handshake: Int?
    private var readyRequest: Int?
    private var appleReady = false
    private var apple = AppleSession()
    private var latest: [String: Any]?
    private var frames: [String: [String: Any]] = [:]

    init(context: ExactModuleContext) {
        self.context = context
        if let destination = context.file("app:/tmp/previews/view") {
            ChatPreview.removeAbandoned(in: destination.deletingLastPathComponent())
        }
    }

    private func open() throws -> URLSessionWebSocketTask {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/conduitd/bin/conduitd")
        let directory: URL
        if context.agent {
            directory = context.data.appendingPathComponent("conduitd", isDirectory: true)
        } else {
            directory = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("app.conduit.exact")
        }
        let token = base64url(try randomBytes())
        var bootstrap = try JSONSerialization.data(withJSONObject: [
            "userDataDir": directory.path, "sessionToken": token,
            "masterKey": try storeKey(agent: context.agent).base64EncodedString(), "logLevel": "error",
        ])
        bootstrap.append(10)
        let child = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        child.executableURL = executable
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        try child.run()
        process = child
        input = stdin.fileHandleForWriting
        try stdin.fileHandleForWriting.write(contentsOf: bootstrap)
        let data = stdout.fileHandleForReading.availableData
        guard let ready = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              ready["ready"] as? Bool == true, let port = ready["port"] as? UInt16,
              let url = URL(string: "ws://127.0.0.1:\(port)/rpc") else { throw CoreError.unavailable }
        guard let base = URL(string: "http://127.0.0.1:\(port)") else { throw CoreError.unavailable }
        uploadEndpoint = (base,token)
        var request = URLRequest(url: url)
        request.setValue("app://conduit", forHTTPHeaderField: "Origin")
        request.setValue("conduit.v1, tk." + base64url(Data(token.utf8)), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let ws = URLSession.shared.webSocketTask(with: request)
        ws.resume()
        socket = ws
        let scripted = context.agent && ProcessInfo.processInfo.environment["CONDUIT_EXACT_TEST_APPLE"] == "scripted"
        apple.open(scripted: scripted) { [weak self, weak ws] data in
            if let ws { await self?.forwardApple(data, over: ws) }
        }
        Task { await read(ws) }
        return ws
    }

    private func upload(_ params: [String: Any], reply: ExactReply) async {
        guard let (base, token) = uploadEndpoint,
              let route = params["route"] as? String,
              ["/direct-files", "/upload", "/librechat-files", "/hermes-files"].contains(route),
              let headers = params["headers"] as? [String: String],
              let path = params["picked"] as? String, path.hasPrefix("app:/tmp/picked/"),
              let file = context.file(path), path == "app:/tmp/picked/" + file.lastPathComponent
        else { return reply.fail("Invalid file") }
        var request = URLRequest(url: base.appendingPathComponent(String(route.dropFirst())))
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = headers
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("app://conduit", forHTTPHeaderField: "Origin")
        do {
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            guard let http = response as? HTTPURLResponse,
                  let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return reply.fail("Upload refused") }
            if route == "/direct-files", http.statusCode == 400,
               value["code"] as? String == "rpc.invalidParams",
               let args = value["args"] as? [String: String], args["reason"] != nil {
                let refusal = args.filter { $0.key == "reason" || $0.key == "limit" }
                return reply.send(["error": ["data": ["code": "rpc.invalidParams", "args": refusal]]])
            }
            guard (200..<300).contains(http.statusCode) else { return reply.fail("Upload refused") }
            reply.send(["result": value])
        } catch {
            reply.fail("Upload failed")
        }
    }

    private func closeImage() {
        previewID = nil
        picture?.close()
        picture = nil
    }

    private func preview(_ params: [String: Any], reply: ExactReply) async {
        guard let (base, token) = uploadEndpoint,
              let account = params["account"] as? String, let file = params["file"] as? String,
              [account, file].allSatisfy({ $0.wholeMatch(of: #/[a-zA-Z0-9_-]+/#) != nil })
        else { return reply.fail("Invalid picture") }
        closeImage()
        let id = UUID()
        previewID = id
        let url = base.appendingPathComponent("files").appendingPathComponent(account).appendingPathComponent(file)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("app://conduit", forHTTPHeaderField: "Origin")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (temp, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: temp) }
            let formats = ["image/jpeg": "jpg", "image/png": "png", "image/gif": "gif",
                           "image/webp": "webp", "image/bmp": "bmp"]
            guard previewID == id, uploadEndpoint?.0 == base, response.url == url,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  (try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0,
                  let ext = formats[response.mimeType ?? ""]
            else { return reply.fail("Picture unavailable") }
            let path = "app:/tmp/previews/view-\(id.uuidString).\(ext)"
            guard let target = context.file(path) else { return reply.fail("No temporary storage") }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            picture = try ChatPreview(download: temp, target: target)
            reply.send(["result": ["path": path]])
        } catch {
            reply.fail("Picture unavailable")
        }
    }

    func send(_ data: Data, reply: ExactReply) async {
        do {
            guard var frame = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CoreError.invalidResponse
            }
            if frame["method"] as? String == "latest" {
                let id = (frame["params"] as? [String: Any])?["messageId"] as? String
                var selected = id.flatMap { frames[$0] } ?? latest
                if !frames.isEmpty { selected?["runningIds"] = Array(frames.keys) }
                reply.send(["result": selected as Any? ?? NSNull()])
                return
            }
            if frame["method"] as? String == "closeImage" {
                closeImage()
                return reply.send(["result": [String: Any]()])
            }
            let ws = try socket ?? open()
            if frame["method"] as? String == "previewImage" {
                guard let params = frame["params"] as? [String: Any] else { return reply.fail("Invalid picture") }
                return await preview(params, reply: reply)
            }
            if frame["method"] as? String == "upload" {
                guard let params = frame["params"] as? [String: Any] else { return reply.fail("Invalid file") }
                return await upload(params, reply: reply)
            }
            serial += 1
            frame["id"] = serial
            frame["jsonrpc"] = "2.0"
            let text = String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
            if !appleReady && readyRequest == nil && handshake == nil && frame["method"] as? String == "system.handshake" {
                handshake = serial
            }
            waiting[serial] = reply
            try await ws.send(.string(text))
        } catch {
            if !waiting.values.contains(where: { $0 === reply }) { reply.fail("Core unavailable") }
            close()
        }
    }

    private func reportApple(_ report: [String: Any], over ws: URLSessionWebSocketTask) async throws {
        serial += 1
        if report["kind"] as? String == "ready" { readyRequest = serial }
        let frame: [String: Any] = [
            "jsonrpc": "2.0", "method": "apple.report", "id": serial, "params": report,
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        try await ws.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func forwardApple(_ data: Data, over ws: URLSessionWebSocketTask) async {
        guard socket === ws else { return }
        do {
            if let report = try apple.number(data) { try await reportApple(report, over: ws) }
        } catch {
            if socket === ws { close() }
        }
    }

    private func read(_ ws: URLSessionWebSocketTask) async {
        do {
            while socket === ws {
                guard case .string(let text) = try await ws.receive(),
                      let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                else { throw CoreError.invalidResponse }
                if let id = message["id"] as? Int {
                    if handshake == id {
                        handshake = nil
                        if message["error"] == nil {
                            try await reportApple(apple.ready(), over: ws)
                        }
                    } else if readyRequest == id {
                        readyRequest = nil
                        appleReady = message["error"] == nil
                    }
                    waiting.removeValue(forKey: id)?.send(message)
                } else if let envelope = message["params"] as? [String: Any],
                          let event = envelope["event"] as? String {
                    switch event {
                    case "apple.command":
                        if let payload = envelope["payload"] as? [String: Any] {
                            try apple.command(payload)
                        }
                    case "turn.started":
                        frames.removeAll()
                        latest = nil
                        context.changed("answer")
                    case "turn.blocks", "turn.delta", "turn.completed", "turn.failed", "messages.merge":
                        let payload = envelope["payload"] as? [String: Any]
                        let previous = latest?["payload"] as? [String: Any]
                        if event == "messages.merge" || previous?["chatId"] as? String != payload?["chatId"] as? String {
                            frames.removeAll()
                        }
                        if let id = payload?["messageId"] as? String {
                            frames[id] = event == "turn.blocks" || event == "turn.delta" ? envelope : nil
                        }
                        latest = envelope
                        context.changed("answer")
                        let endedMerge = event == "messages.merge" &&
                            payload?["running"] as? Bool == false
                        if endedMerge || event == "turn.completed" || event == "turn.failed" {
                            context.changed("thread")
                        }
                    case "accounts.changed":
                        frames.removeAll()
                        latest = nil
                        context.changed("answer")
                        context.changed("accounts")
                    case "socket.health": context.changed("connection")
                    case "chats.changed": context.changed("history")
                    case "queue.changed": context.changed("queue")
                    case "notes.changed": context.changed("notes")
                    case "capabilities.changed", "settings.changed": context.changed("settings")
                    case "models.changed": context.changed("models")
                    default: break
                    }
                }
            }
        } catch {
            if socket === ws { close() }
        }
    }

    func close() {
        closeImage()
        appleReady = false
        readyRequest = nil
        apple.close()
        handshake = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        uploadEndpoint = nil
        try? input?.close()
        input = nil
        process = nil
        frames.removeAll()
        latest = nil
        for reply in waiting.values { reply.fail("Core closed") }
        waiting.removeAll()
    }
}

final class Conduit: ExactModule {
    private lazy var core = Core(context: context)

    override func later(_ request: [String: Any], reply: ExactReply) {
        guard let frame = try? JSONSerialization.data(withJSONObject: request) else {
            return reply.fail("Invalid request")
        }
        Task { [core] in await core.send(frame, reply: reply) }
    }

    override func destroy() {
        Task { [core] in await core.close() }
    }
}

let exactModule: ExactModule.Type = Conduit.self
