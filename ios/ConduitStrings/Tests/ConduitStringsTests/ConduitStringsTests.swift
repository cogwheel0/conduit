@testable import ConduitStrings
import XCTest

/// The fixture strings (`Tests/Fixtures`), generated like the real ones.
struct FixtureStrings {
  let table: StringTable

  init(_ languageTag: String) {
    table = StringTable(
      bundle: .module,
      localizations: Self.localizations,
      preferredLanguages: [languageTag]
    )
  }
}

final class ConduitStringsTests: XCTestCase {
  func testEveryAccessorResolvesInEnglish() throws {
    let strings = ConduitStrings(languageTag: "en")
    XCTAssertEqual(strings.localization, "en")
    let english = try englishTemplate()
    // No listed key has a placeholder yet, so every accessor is a property.
    XCTAssertEqual(ConduitStrings.textAccessors.map(\.key), try listedKeys())
    for (key, accessor) in ConduitStrings.textAccessors {
      XCTAssertEqual(strings[keyPath: accessor], english[key], key)
    }
    XCTAssertEqual(strings.archived, "Archived")
    XCTAssertEqual(strings.deleteChatMessage, "This chat will be permanently deleted.")
  }

  func testEveryLocalizationHasEveryListedKey() {
    for localization in ConduitStrings.localizations {
      let strings = ConduitStrings(languageTag: localization, preferredLanguages: [])
      XCTAssertEqual(strings.localization, localization)
      for (key, accessor) in ConduitStrings.textAccessors {
        XCTAssertNotEqual(strings[keyPath: accessor], key, "\(key) in \(localization)")
      }
    }
    XCTAssertEqual(ConduitStrings(languageTag: "pl").unarchive, "Przywróć z archiwum")
  }

  func testTheAppLanguageWinsOverTheSystemAndUnknownOnesFallBack() {
    XCTAssertEqual(
      ConduitStrings(languageTag: "pl", preferredLanguages: ["de-DE"]).localization, "pl")
    XCTAssertEqual(
      ConduitStrings(languageTag: nil, preferredLanguages: ["xx", "de-DE"]).localization, "de")
    XCTAssertEqual(
      ConduitStrings(languageTag: nil, preferredLanguages: ["xx"]).localization, "en")
    XCTAssertEqual(
      ConduitStrings(languageTag: "zh-Hant", preferredLanguages: []).localization, "zh-Hant")
    XCTAssertEqual(
      ConduitStrings(languageTag: "zh-TW", preferredLanguages: []).localization, "zh-Hant")
    XCTAssertEqual(
      ConduitStrings(languageTag: "zh-Hans-TW", preferredLanguages: []).localization, "zh-Hans")
    XCTAssertEqual(
      ConduitStrings(languageTag: "zh", preferredLanguages: []).localization, "zh-Hans")
  }

  func testPlainAndEscapedText() {
    XCTAssertEqual(FixtureStrings("en").boxTitle, "Boxes")
    XCTAssertEqual(FixtureStrings("en").quotedNote, "Say \"hi\" \\ 100% done's\nnext line")
    XCTAssertEqual(FixtureStrings("pl").quotedNote, "Powiedz \"cześć\" \\ 100% gotowe\nnastępna linia")
  }

  func testPlaceholdersAreSubstitutedInTheTranslationsOrder() {
    XCTAssertEqual(FixtureStrings("en").greeting(name: "Ada"), "Hello, Ada!")
    XCTAssertEqual(FixtureStrings("pl").greeting(name: "Ada"), "Cześć, Ada!")
    XCTAssertEqual(FixtureStrings("en").shelfPosition(index: 2, total: 12), "Shelf 2 of 12")
    XCTAssertEqual(FixtureStrings("en").itemByOwner(item: "Lamp", owner: "Ada"), "Lamp by Ada")
    XCTAssertEqual(FixtureStrings("pl").itemByOwner(item: "Lampa", owner: "Ada"), "Ada: Lampa")
    XCTAssertEqual(FixtureStrings("zh-Hant").itemByOwner(item: "燈", owner: "Ada"), "Ada 的 燈")
    // A percent sign in a value is not a format.
    XCTAssertEqual(FixtureStrings("en").greeting(name: "100%d"), "Hello, 100%d!")
  }

  func testEnglishPlurals() {
    let en = FixtureStrings("en")
    XCTAssertEqual(en.boxCount(count: 0), "No boxes")
    XCTAssertEqual(en.boxCount(count: 1), "1 box")
    XCTAssertEqual(en.boxCount(count: 2), "2 boxes")
    XCTAssertEqual(en.boxesInRoom(room: "Attic", count: 1), "Attic: 1 box (100%)")
    XCTAssertEqual(en.boxesInRoom(room: "Attic", count: 2), "Attic: 2 boxes (100%)")
  }

  func testPolishPluralsUseFewAndMany() {
    let pl = FixtureStrings("pl")
    XCTAssertEqual(pl.boxCount(count: 0), "Brak pudełek")
    XCTAssertEqual(pl.boxCount(count: 1), "1 pudełko")
    XCTAssertEqual(pl.boxCount(count: 2), "2 pudełka")
    XCTAssertEqual(pl.boxCount(count: 5), "5 pudełek")
    XCTAssertEqual(pl.boxCount(count: 22), "22 pudełka")
    XCTAssertEqual(pl.boxesInRoom(room: "Strych", count: 12), "Strych: 12 pudełek (100%)")
  }

  func testAPluralWithOnlyOtherUsesItForEveryCountButZero() {
    let zh = FixtureStrings("zh-Hant")
    XCTAssertEqual(zh.boxCount(count: 0), "沒有箱子")
    XCTAssertEqual(zh.boxCount(count: 1), "1 個箱子")
    XCTAssertEqual(zh.boxesInRoom(room: "閣樓", count: 3), "閣樓：3 個箱子（100%）")
  }

  // The package's own inputs, read from the checkout.

  private var packageRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func listedKeys() throws -> [String] {
    let text = try String(contentsOf: packageRoot.appendingPathComponent("keys.txt"), encoding: .utf8)
    return text.split(separator: "\n").compactMap { line in
      let key = line.split(separator: "#", omittingEmptySubsequences: false).first?
        .trimmingCharacters(in: .whitespaces) ?? ""
      return key.isEmpty ? nil : key
    }
  }

  private func englishTemplate() throws -> [String: String] {
    let url = packageRoot.appendingPathComponent("../../lib/l10n/app_en.arb")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    return (json ?? [:]).compactMapValues { $0 as? String }
  }
}
