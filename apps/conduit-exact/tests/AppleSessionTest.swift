import Foundation

@main
enum AppleSessionTest {
    static func main() async throws {
        var session = AppleSession()
        let (responses, receiver) = AsyncStream<Data>.makeStream()
        session.open(scripted: true) { receiver.yield($0) }
        defer { session.close() }
        var next = responses.makeAsyncIterator()

        try session.command(["kind": "start", "id": 1, "request": ["model": "onDevice", "runId": "test"]])
        let rejection = try session.number(await next.next()!)
        precondition(rejection?["ok"] as? Bool == false)
        precondition(session.ready()["runs"] as? [String] == [])

        let request: [String: Any] = [
            "model": "onDevice", "runId": "test",
            "messages": [["role": "user", "content": "Test"]],
        ]
        try session.command(["kind": "start", "id": 2, "request": request])
        let start = try session.number(await next.next()!)
        precondition(start?["ok"] as? Bool == true)
        precondition(session.ready()["runs"] as? [String] == ["test"])
        var seq = 0
        while let data = await next.next() {
            let frame = try session.number(data)!
            seq += 1
            precondition(frame["seq"] as? Int == seq)
            if frame["kind"] as? String == "done" { break }
        }
        precondition(seq > 1 && session.ready()["runs"] as? [String] == [])
    }
}
