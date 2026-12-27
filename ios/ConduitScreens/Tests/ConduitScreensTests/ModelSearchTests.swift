import XCTest

@testable import ConduitScreens

/// The app's model picker, held to the core's cases for its search
/// (`packages/conduit_core/test/fixtures/more_models_search.json`).
final class ModelSearchTests: XCTestCase {
  private struct Shared: Decodable {
    struct Model: Decodable {
      let id: String
      let name: String
      let subtitle: String?
      let tags: [String]?
    }
    struct Case: Decodable {
      let name: String
      let query: String
      let expected: [String]
    }
    let models: [Model]
    let featured: [String]
    let cases: [Case]
  }

  func testTheSharedCases() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("more_models_search.json")
    let shared = try JSONDecoder().decode(Shared.self, from: Data(contentsOf: url))
    XCTAssertFalse(shared.cases.isEmpty)
    let more = shared.models.filter { !shared.featured.contains($0.id) }
    for row in shared.cases {
      let found = ModelSearch.moreModels(more, all: shared.models, query: row.query) {
        [$0.id, $0.name, $0.subtitle ?? ""] + ($0.tags ?? [])
      }
      XCTAssertEqual(found.map(\.id), row.expected, row.name)
    }
  }
}
