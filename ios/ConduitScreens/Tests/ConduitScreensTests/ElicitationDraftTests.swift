import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The native form card's draft and its dates, held to the core's own cases
/// (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`):
/// what Submit sends, what the date picker writes, and which server defaults
/// it can show.
final class ElicitationDraftTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("packages/conduit_core/test/fixtures/transcript/elicitation_draft.json")

  private func cases() throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as! [String: Any]
  }

  private static func format(_ name: String) -> ChatElicitationFormat {
    switch name {
    case "date": .date
    case "dateTime": .dateTime
    case "email": .email
    case "uri": .uri
    default: .none
    }
  }

  private static func zone(_ minutes: Int) -> TimeZone { TimeZone(secondsFromGMT: minutes * 60)! }

  func testTheCoresDraftCasesHold() throws {
    let drafts = try cases()["drafts"] as! [[String: Any]]
    XCTAssertEqual(drafts.count, 7)
    for testCase in drafts {
      let name = testCase["name"] as! String
      let fields = (testCase["fields"] as! [[String: Any]]).map { field in
        ChatElicitationFieldDto(
          name: field["name"] as! String, title: field["name"] as! String,
          kind: ChatElicitationFieldKind(rawValue: field["kind"] as! String),
          format: Self.format(field["format"] as? String ?? "none"),
          options: field["options"] as? [String] ?? [],
          defaultText: field["defaultText"] as? String,
          defaultBoolean: field["defaultBoolean"] as? Bool,
          defaultChoices: field["defaultChoices"] as? [Int] ?? [])
      }
      var draft = ElicitationDraft(fields)
      for step in testCase["steps"] as! [[String: Any]] {
        let field = step["field"] as! String
        switch step["do"] as! String {
        case "type": draft.type(field, step["text"] as! String)
        case "clear": draft.clear(field)
        case "pickBoolean": draft.pickBoolean(field, step["value"] as! Bool)
        case "pick": draft.pick(field, step["index"] as! Int)
        default: XCTFail("\(name): unknown step")
        }
      }
      let expected = (testCase["values"] as! [[String: Any]]).map { value in
        ChatElicitationValueDto(
          name: value["name"] as! String, text: value["text"] as? String, boolean: value["boolean"] as? Bool,
          choices: value["choices"] as? [Int])
      }
      XCTAssertEqual(draft.values, expected, name)
    }
  }

  func testTheDatePickerWritesWhatTheCoreTakes() throws {
    let dates = try cases()["dates"] as! [[String: Any]]
    XCTAssertEqual(dates.count, 8)
    for testCase in dates {
      let name = testCase["name"] as! String
      let zone = Self.zone(testCase["offsetMinutes"] as! Int)
      let shown = Array(testCase["shown"] as! String)
      func part(_ range: Range<Int>) -> Int { Int(String(shown[range]))! }
      let date = ElicitationDates.calendar(zone).date(
        from: DateComponents(
          year: part(0..<4), month: part(5..<7), day: part(8..<10), hour: part(11..<13), minute: part(14..<16),
          second: part(17..<19)))!
      XCTAssertEqual(
        ElicitationDates.wire(date, Self.format(testCase["format"] as! String), in: zone),
        testCase["sent"] as? String, name)
    }
  }

  func testThePickerShowsExactlyTheDefaultsTheCoreTakes() throws {
    let defaults = try cases()["defaults"] as! [[String: Any]]
    XCTAssertEqual(defaults.count, 14)
    for testCase in defaults {
      let name = testCase["name"] as! String
      let format = Self.format(testCase["format"] as! String)
      let zone = Self.zone(testCase["offsetMinutes"] as! Int)
      let parsed = ElicitationDates.parse(testCase["text"] as! String, format, in: zone)
      let shows: String? = parsed.map { date in
        let parts = ElicitationDates.calendar(zone).dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let day = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        return format == .date ? day : day + String(format: "T%02d:%02d", parts.hour!, parts.minute!)
      }
      XCTAssertEqual(shows, testCase["shows"] as? String, name)
    }
  }
}
