@testable import ConduitStrings
import XCTest

/// The fixture strings (`Tests/Fixtures`), generated like the real ones.
struct FixtureStrings {
  let table: StringTable

  init(_ languageTag: String) {
    table = StringTable(
      localizations: Self.localizations,
      preferredLanguages: [languageTag],
      table: Self.table
    )
  }
}

final class ConduitStringsTests: XCTestCase {
  func testEveryAccessorResolvesInEnglish() throws {
    let strings = ConduitStrings(languageTag: "en")
    XCTAssertEqual(strings.localization, "en")
    let english = try englishTemplate()
    // Every listed key is a property but the ones with counts or text to
    // fill in.
    let withArguments: Set = [
      "hermesScheduledRunsHidden", "hermesSchedulesSummary", "hermesRoomBotCount",
      "nativeChatPageSources", "thoughtForDuration", "toolCallUsed", "toolCallRunning",
      "markdownDetailsGroupPendingTitle", "markdownDetailsGroupCompleteTitle",
      "thinkingElapsedMinutes", "thinkingElapsedSeconds", "deleteMessagesMessage",
      "usageContextWindowValue", "usageTokensPerSecond", "usageTokenCount", "usageSecondsFormat",
      "nativeChatPagePicksNotCopied", "directMcpContentPromptHeading", "directMcpContentResourceHeading",
      "charCount", "queuedDraftsCount", "hermesChangedFiles", "hermesChangedFilesMore", "hermesDiffLineCounts",
      "workspacePromptHistoryDiffAddedLine", "workspacePromptHistoryDiffRemovedLine", "embedLoadFailedWithStatus",
      "chatSettingErrorRange", "chatSettingErrorMinimum", "hermesClarifyProgress", "directMcpApprovalAlwaysMessage",
      "libreChatApprovalRun", "libreChatQuestionProgress",
      "hermesContextUsed", "hermesContextPercentFull", "hermesContextRequestEstimate", "hermesContextUsedPercent",
      "hermesContextResets", "hermesContextLeftOf", "hermesContextRenews", "hermesContextRateLimitedUntil",
      "hermesContextUsageLevel", "hermesContextCompactedTokens", "hermesContextCompactedMessages",
      "chatComparisonSlotLabel", "chatCompareErrorModelUnavailable", "chatCompareErrorVision",
      "chatCompareErrorTerminal", "chatCompareErrorInterpreter", "chatCompareErrorEffortOverride",
      "chatCompareModelPair", "chatCompareOnlyDraws", "chatCompareOnlySearches",
      "hermesApprovalCost", "hermesApprovalSpentOfLimit", "hermesApprovalSpent", "hermesApprovalSpendLimit",
      "openWebUiElicitationInvalidValue",
      "fileRefusalTooManyImages", "fileRefusalTooManyFiles", "fileRefusalTooLargeTogether", "fileRefusalFileTooLarge",
      "fileRefusalFileUnreadable", "fileRefusalFileEmpty", "fileRefusalFileUnsupported", "fileRefusalFileLocked",
      "fileRefusalTooManyPages", "fileRefusalUnpacksTooLarge", "fileRefusalNotUtf8",
      "fileRefusalAttachedForAnotherModel", "fileRefusalNotSentWithEdit",
      "chatStatusSearchingKnowledge", "chatStatusSources", "chatBackendSignInRequired",
      "earlierMessagesTitle", "earlierMessagesMessage",
    ]
    XCTAssertEqual(
      ConduitStrings.textAccessors.map(\.key),
      try listedKeys().filter { !withArguments.contains($0) })
    XCTAssertEqual(strings.nativeChatPageSources(count: 1), "1 Source")
    XCTAssertEqual(strings.nativeChatPageSources(count: 4), "4 Sources")
    XCTAssertEqual(ConduitStrings(languageTag: "pl").nativeChatPageSources(count: 5), "5 źródeł")
    XCTAssertEqual(strings.toolCallUsed(name: "tide_table"), "Used tide_table")
    XCTAssertEqual(strings.hermesScheduledRunsHidden(count: 1), "1 scheduled run hidden")
    XCTAssertEqual(strings.hermesScheduledRunsHidden(count: 3), "3 scheduled runs hidden")
    XCTAssertEqual(
      ConduitStrings(languageTag: "ru").hermesScheduledRunsHidden(count: 21),
      "Скрыт 21 запланированный запуск")
    XCTAssertEqual(strings.hermesSchedulesSummary(active: 2, total: 1), "2 active · 1 schedule")
    XCTAssertEqual(strings.hermesSchedulesSummary(active: 1, total: 3), "1 active · 3 schedules")
    XCTAssertEqual(strings.deleteMessagesMessage(count: 1), "Delete 1 message?")
    XCTAssertEqual(strings.deleteMessagesMessage(count: 2), "Delete 2 messages?")
    XCTAssertEqual(strings.hermesRoomBotCount(count: 1), "1 bot")
    XCTAssertEqual(strings.hermesRoomBotCount(count: 3), "3 bots")
    XCTAssertEqual(ConduitStrings(languageTag: "fr").hermesRoomBotCount(count: 0), "0 bot")
    let polish = ConduitStrings(languageTag: "pl")
    XCTAssertEqual(polish.hermesSchedulesSummary(active: 1, total: 1), "1 aktywny · 1 harmonogram")
    XCTAssertEqual(polish.hermesSchedulesSummary(active: 5, total: 22), "5 aktywnych · 22 harmonogramy")
    XCTAssertEqual(polish.hermesRoomBotCount(count: 1), "1 bot")
    XCTAssertEqual(polish.hermesRoomBotCount(count: 5), "5 botów")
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

  // A localization the generated switch did not name would get English's
  // table: each other one has a string of its own.
  func testEveryLocalizationHasATableOfItsOwn() {
    func differsFromEnglish(_ table: StringTable, _ english: StringTable, _ keys: [String]) -> Bool {
      keys.contains { table.text($0) != english.text($0) }
    }
    let keys = ConduitStrings.textAccessors.map(\.key)
    let english = ConduitStrings(languageTag: "en", preferredLanguages: []).table
    for localization in ConduitStrings.localizations where localization != "en" {
      let table = ConduitStrings(languageTag: localization, preferredLanguages: []).table
      XCTAssertTrue(differsFromEnglish(table, english, keys), localization)
    }
    let fixtureKeys = FixtureStrings.textAccessors.map(\.key)
    for localization in FixtureStrings.localizations where localization != "en" {
      XCTAssertTrue(
        differsFromEnglish(FixtureStrings(localization).table, FixtureStrings("en").table, fixtureKeys),
        localization)
    }
  }

  func testAKeyTheTableLacksReadsAsTheKey() {
    let table = FixtureStrings("pl").table
    XCTAssertEqual(table.text("noSuchKey"), "noSuchKey")
    XCTAssertEqual(table.format("noSuchKey", [1]), "noSuchKey")
  }

  // The rules stand in for a `.stringsdict`: for every localization, the
  // case they pick is the one Foundation picks from a `.stringsdict` with the
  // same cases, for the counts where the languages differ.
  func testPluralRulesPickWhatFoundationPicks() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let caseSets: [[PluralCategory]] = [
      PluralCategory.allCases, [.one, .other], [.zero, .other], [.zero, .one, .few, .many, .other],
      [.few, .many, .other],
    ]
    let counts = Array(-25...130) + [1000, 1001, 1002, 1011, 1021, 100_000, 1_000_000, 1_000_001, 2_000_000]
    for localization in ConduitStrings.localizations {
      let rule = ConduitStrings.table(localization).rule
      for (index, categories) in caseSets.enumerated() {
        let dir = root.appendingPathComponent("\(localization)-\(index)/\(localization).lproj")
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        var variable: [String: String] = [
          "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "ld",
        ]
        for category in categories { variable["\(category)"] = "\(category)" }
        let dict: [String: Any] = ["count": ["NSStringLocalizedFormatKey": "%#@n@", "n": variable]]
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
          .write(to: dir.appendingPathComponent("Localizable.stringsdict"))
        let bundle = try XCTUnwrap(Bundle(path: dir.path))
        let format = bundle.localizedString(forKey: "count", value: nil, table: nil)
        let cases = Dictionary(uniqueKeysWithValues: categories.map { ($0, "\($0)") })
        for count in counts {
          let foundation = String(format: format, locale: Locale(identifier: localization), arguments: [count])
          XCTAssertEqual(rule.pick(count, from: cases), foundation, "\(localization) \(count) \(categories)")
        }
      }
    }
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

  func testPlaceholdersNamedLikeTheTablesMembersOrKeywords() {
    XCTAssertEqual(
      FixtureStrings("en").placedOn(item: "Lamp", table: "Desk", self: "Ada"), "Lamp on Desk by Ada")
    XCTAssertEqual(
      FixtureStrings("zh-Hant").placedOn(item: "燈", table: "桌", self: "Ada"), "Ada 把 燈 放在 桌")
  }

  func testEachPluralOfAMessageKeepsItsOwnCases() {
    XCTAssertEqual(FixtureStrings("en").petsAndHats(n: 1, n1: 2), "1 cat, 1 hat, 2 dogs")
    XCTAssertEqual(FixtureStrings("pl").petsAndHats(n: 5, n1: 2), "5 kotów, 5 czapek, 2 psy")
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
