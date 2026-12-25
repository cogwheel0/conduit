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
