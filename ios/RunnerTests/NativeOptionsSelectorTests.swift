import UIKit
import XCTest

@testable import Runner

/// The play buttons of the native option list, which leave its choice alone.
@MainActor
final class NativeOptionsSelectorTests: XCTestCase {
  private func makeList(
    more: Int = 0, filtered: Bool = true,
    onSelect: @escaping (String) -> Void = { _ in }
  ) throws -> NativeOptionsSelectorTableViewController {
    var payload: [String: Any] = [
      "title": "Voices", "selectedOptionId": "iris",
      "options": [
        ["id": "iris", "label": "Iris", "sampleLabel": "Play a sample of Iris"],
        ["id": "maple", "label": "Maple", "sampleLabel": "Play a sample of Maple"],
        ["id": "plain", "label": "Plain"],
      ] + (0..<more).map { ["id": "more-\($0)", "label": "Voice \($0)"] },
    ]
    if filtered { payload["filterAllLabel"] = "All languages" }
    let list = try XCTUnwrap(
      NativeOptionsSelectorTableViewController.makeForTesting(
        payload, filterGroup: nil, onSelect: onSelect)
        as? NativeOptionsSelectorTableViewController)
    // Rows exist only in a list that is laid out in a window.
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    window.rootViewController = list
    window.isHidden = false
    list.view.layoutIfNeeded()
    addTeardownBlock { @MainActor in window.isHidden = true }
    return list
  }

  private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
    view.subviews.flatMap { ($0 as? T).map { [$0] } ?? views(type, in: $0) }
  }

  private func button(_ row: Int, in list: UIViewController) throws -> UIButton {
    let table = try XCTUnwrap(views(UITableView.self, in: list.view).first)
    let cell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: row, section: 0)))
    return try XCTUnwrap(
      views(UIButton.self, in: cell.contentView)
        .first { $0.accessibilityIdentifier == "option-sample" })
  }

  func testButtonsFollowWhatPlaysAndSendTheirOption() throws {
    let list = try makeList()
    var asked: [String] = []
    list.onSample = { asked.append($0) }
    XCTAssertFalse(try button(0, in: list).isEnabled)
    XCTAssertTrue(try button(2, in: list).isHidden)

    list.updateSamples(NativeOptionSamples(enabled: true, stopLabel: "Stop"))
    let maple = try button(1, in: list)
    XCTAssertFalse(maple.isHidden)
    XCTAssertTrue(maple.isEnabled)
    XCTAssertEqual(maple.accessibilityLabel, "Play a sample of Maple")
    maple.sendActions(for: .touchUpInside)
    XCTAssertEqual(asked, ["maple"])

    list.updateSamples(
      NativeOptionSamples(playingOptionId: "maple", enabled: true, stopLabel: "Stop"))
    XCTAssertEqual(maple.accessibilityLabel, "Stop")
    XCTAssertEqual(try button(0, in: list).accessibilityLabel, "Play a sample of Iris")
  }

  func testTheSearchFieldSpeaksTheAppsLanguage() throws {
    let key = "flutter.locale_code_v1"
    let before = UserDefaults.standard.string(forKey: key)
    addTeardownBlock { UserDefaults.standard.set(before, forKey: key) }
    for (language, word) in [("fr", "Rechercher"), ("de", "Suchen")] {
      UserDefaults.standard.set(language, forKey: key)
      XCTAssertEqual(
        try makeList().navigationItem.searchController?.searchBar.placeholder, word)
    }
  }

  func testASearchThatMatchesNothingSaysSoUntilItMatchesAgain() throws {
    let list = try makeList()
    let table = try XCTUnwrap(views(UITableView.self, in: list.view).first)
    let search = try XCTUnwrap(list.navigationItem.searchController)
    for (query, says) in [("lighthouse", true), ("maple", false), ("lighthouse", true), ("", false)] {
      search.searchBar.text = query
      search.searchResultsUpdater?.updateSearchResults(for: search)
      XCTAssertEqual((table.tableFooterView as? UILabel)?.text?.isEmpty == false, says, query)
    }
  }

  func testTheRowBesideAButtonChoosesItself() throws {
    var chosen: [String] = []
    let list = try makeList { chosen.append($0) }
    let table = try XCTUnwrap(views(UITableView.self, in: list.view).first)
    let cell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 1, section: 0)))
    let elements = try XCTUnwrap(cell.accessibilityElements as? [UIView])
    XCTAssertEqual(elements.map(\.accessibilityLabel), ["Maple", "Play a sample of Maple"])
    XCTAssertTrue(elements[0].accessibilityActivate())
    XCTAssertEqual(chosen, ["maple"])
    XCTAssertGreaterThanOrEqual(cell.contentView.frame.height, 44)
    XCTAssertTrue(cell.contentView.bounds.contains(elements[1].frame))
  }

  func testTheNoticeShowsUntilItIsTakenBack() throws {
    let list = try makeList()
    func notice() -> UILabel? {
      views(UILabel.self, in: list.view).first { $0.accessibilityIdentifier == "options-notice" }
    }
    XCTAssertEqual(notice()?.superview?.isHidden, true)
    list.updateSamples(NativeOptionSamples(enabled: true, stopLabel: "Stop", notice: "Not now."))
    XCTAssertEqual(notice()?.text, "Not now.")
    XCTAssertEqual(notice()?.superview?.isHidden, false)
    list.updateSamples(NativeOptionSamples(enabled: true, stopLabel: "Stop"))
    XCTAssertEqual(notice()?.superview?.isHidden, true)
  }

  func testTheLastRowScrollsClearOfTheNotice() throws {
    for (filtered, size) in [
      (true, UIContentSizeCategory.large), (false, .large),
      (true, .accessibilityExtraExtraExtraLarge),
    ] {
      let list = try makeList(more: 40, filtered: filtered)
      if #available(iOS 17.0, *) { list.traitOverrides.preferredContentSizeCategory = size }
      list.view.layoutIfNeeded()
      let table = try XCTUnwrap(views(UITableView.self, in: list.view).first)
      let card = try XCTUnwrap(
        views(UILabel.self, in: list.view)
          .first { $0.accessibilityIdentifier == "options-notice" }?.superview)
      func show(_ notice: String?) {
        list.updateSamples(NativeOptionSamples(enabled: true, stopLabel: "Stop", notice: notice))
        list.view.layoutIfNeeded()
      }
      let before = table.contentInset.bottom
      table.contentOffset.y = 300
      table.layoutIfNeeded()
      let place = table.contentOffset.y

      show("This voice can’t be played right now.")
      XCTAssertEqual(table.contentOffset.y, place)
      let last = IndexPath(row: table.numberOfRows(inSection: 0) - 1, section: 0)
      // Twice: the first way there replaces estimated row heights with real ones.
      for _ in 0..<2 {
        table.scrollToRow(at: last, at: .bottom, animated: false)
        table.layoutIfNeeded()
      }
      let row = table.convert(table.rectForRow(at: last), to: list.view)
      XCTAssertLessThanOrEqual(row.maxY, card.frame.minY)

      show(nil)
      XCTAssertEqual(table.contentInset.bottom, before)
    }
  }

  func testTheListSaysWhenItComesAndGoes() throws {
    let list = try makeList()
    var shown: [Bool] = []
    list.onSamplesShown = { shown.append($0) }
    list.viewWillAppear(false)
    list.viewWillDisappear(false)
    XCTAssertEqual(shown, [true, false])
  }
}

/// The model list keeps its pictures (#687): the ones the app had fetched
/// before arrive while the sheet is still on its way, and a list drawn again
/// does not show initials in between.
@MainActor
final class NativeModelPicturesTests: XCTestCase {
  func testAnUpdateForASheetOnItsWayIsAppliedOnceItIsUp() {
    let held = NativeSheetHeldUpdates()
    var shown: String?
    var applied: [String] = []
    func update(_ name: String, for sheet: String) {
      applyNativeSheetModelUpdateSynchronouslyOnMain(
        presentationId: sheet, activePresentationId: { shown }, held: held,
        update: { applied.append(name) })
    }
    let up = expectation(description: "presented")
    held.begin("second")
    nativeWhenModalChainIdle(from: { nil }) {
      shown = "second"
      held.end("second", isUp: true)
      up.fulfill()
    }
    update("kite", for: "second")
    update("gull", for: "second")
    update("old", for: "first")
    XCTAssertEqual(applied, [], "the sheet is not up yet")
    wait(for: [up], timeout: 1)
    XCTAssertEqual(applied, ["kite", "gull"])
    update("tern", for: "second")
    XCTAssertEqual(applied, ["kite", "gull", "tern"])

    held.begin("refused")
    update("lost", for: "refused")
    held.end("refused", isUp: false)
    XCTAssertEqual(applied, ["kite", "gull", "tern"])
  }

  func testAPictureShownBeforeIsThereAtOnce() throws {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image {
      $0.cgContext.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    let data = try XCTUnwrap(image.pngData())
    let row = "sheet:\(UUID().uuidString)"
    func load(_ data: Data, _ done: @escaping (UIImage) -> Void) {
      NativeSheetImageLoader.load(
        data: data, cacheIdentifier: row, targetPixelSize: 16, completion: done)
    }
    let decoded = expectation(description: "decoded")
    load(data) { _ in decoded.fulfill() }
    wait(for: [decoded], timeout: 2)

    var atOnce = false
    load(data) { _ in atOnce = true }
    XCTAssertTrue(atOnce, "the row would show its initial first")
    // Another picture for the same row is not the old one.
    var other = false
    load(Data([0, 1, 2, 3])) { _ in other = true }
    XCTAssertFalse(other)
  }
}

final class NativeMoreModelsTests: XCTestCase {
  func testASearchUnderMoreModelsFindsTheFeaturedOnesToo() throws {
    let all = try ["step": "Step by step", "tide": "Tide tables", "heron": "Heron"]
      .sorted { $0.key > $1.key }
      .map { try XCTUnwrap(NativeModelSelectorOption(["id": $0.key, "name": $0.value])) }
    let more = all.filter { $0.id != "step" }
    func listed(_ query: String) -> [String] {
      nativeMoreModels(more, all: all, query: query).map(\.id)
    }

    XCTAssertEqual(listed("step BY"), ["step"])
    XCTAssertEqual(listed("t"), ["tide", "step"])
    XCTAssertEqual(listed("gull"), [])
    XCTAssertEqual(listed(""), ["tide", "heron"])
  }
}
