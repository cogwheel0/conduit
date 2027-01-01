import Foundation
import Testing

@testable import ConduitScreens

/// The rules that every UI has (`packages/conduit_core/test/fixtures/web_embed/plain_http.json`),
/// whose addresses the core's own test goes through.
@Test func plainHttpIsHeldByTheCoresRules() throws {
  struct Fixture: Decodable { let rules: [[String: [String: String]]] }
  var root = URL(fileURLWithPath: #filePath)
  for _ in 0..<5 { root.deleteLastPathComponent() }
  let file = root.appending(path: "packages/conduit_core/test/fixtures/web_embed/plain_http.json")
  let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
  #expect(PlainHttp.rules == fixture.rules)
}
