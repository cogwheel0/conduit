import Foundation

// The desktop engine invokes a C callback from any thread. One consumer
// forwards its reports in arrival order, including the start acknowledgement.
private final class AppleInbox: @unchecked Sendable {
    static let shared = AppleInbox()
    private let lock = NSLock()
    private var sink: AsyncStream<Data>.Continuation?

    func connect() -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        lock.lock()
        defer { lock.unlock() }
        sink?.finish()
        sink = continuation
        return stream
    }

    func receive(_ json: UnsafePointer<CChar>) {
        lock.lock()
        defer { lock.unlock() }
        sink?.yield(Data(bytes: json, count: strlen(json)))
    }
}

struct AppleSession {
    private var starts = [Int: String]()
    private var runs = [String: Int]()
    private var order = 0
    private var forward: Task<Void, Never>?

    mutating func open(scripted: Bool, report: @escaping @Sendable (Data) async -> Void) {
        let stream = AppleInbox.shared.connect()
        conduit_apple_install({ AppleInbox.shared.receive($0) }, scripted)
        forward = Task {
            for await data in stream {
                if Task.isCancelled { return }
                await report(data)
            }
        }
    }

    mutating func ready() -> [String: Any] {
        order += 1
        return ["kind": "ready", "order": order, "supported": conduit_apple_supported(),
                "runs": Array(runs.keys)]
    }

    mutating func command(_ payload: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        if payload["kind"] as? String == "start",
           let command = payload["id"] as? Int,
           let request = payload["request"] as? [String: Any],
           let id = request["runId"] as? String {
            starts[command] = id
        }
        String(decoding: bytes, as: UTF8.self).withCString { conduit_apple_command($0) }
    }

    mutating func number(_ data: Data) throws -> [String: Any]? {
        guard var frame = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let command = frame["id"] as? Int, let run = starts.removeValue(forKey: command),
           frame["ok"] as? Bool == true {
            runs[run] = 0
        }
        if let id = frame["runId"] as? String, let kind = frame["kind"] as? String {
            guard let last = runs[id] else { return nil }
            frame["seq"] = last + 1
            runs[id] = kind == "done" || kind == "failed" ? nil : last + 1
        }
        order += 1
        frame["order"] = order
        return frame
    }

    mutating func close() {
        forward?.cancel()
        forward = nil
        for id in Set(runs.keys).union(starts.values) {
            try? command(["kind": "cancel", "id": 0, "runId": id])
        }
        starts.removeAll()
        runs.removeAll()
    }
}
