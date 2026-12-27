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
    let letters: [String: String]
  }

  private func readShared() throws -> Shared {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("more_models_search.json")
    return try JSONDecoder().decode(Shared.self, from: Data(contentsOf: url))
  }

  func testEveryLetterWithAccentsIsFoundByTheOneItIs() throws {
    let letters = try readShared().letters
    XCTAssertFalse(letters.isEmpty)
    for (plain, accented) in letters {
      for letter in accented {
        XCTAssertTrue(ModelSearch.matches(plain, [letter.uppercased()]), "\(letter) by \(plain)")
        XCTAssertTrue(ModelSearch.matches(String(letter), [plain]), "\(plain) by \(letter)")
      }
    }
  }

  func testTheSharedCases() throws {
    let shared = try readShared()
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
