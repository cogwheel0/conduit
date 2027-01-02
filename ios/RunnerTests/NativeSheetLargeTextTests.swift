import UIKit
import XCTest

@testable import Runner

/// Rows with a value of their own: beside their words, and under them at the
/// accessibility text sizes.
@MainActor
final class NativeSheetLargeTextTests: XCTestCase {
  private let value = "Harbour office of the northern pier"

  private func page(at size: UIContentSizeCategory) throws -> UITableView {
    let page = try XCTUnwrap(
      makeNativeDetailPageForTesting([
        "id": "test-event", "title": "Event",
        "items": [
          ["id": "test-day", "title": "Start Date", "kind": "date", "value": "2027-01-02T08:00:00"],
          ["id": "test-time", "title": "Start Time", "kind": "time", "value": "2027-01-02T08:00:00"],
          [
            "id": "test-calendar", "title": "Calendar", "kind": "segment", "value": "pier",
            "options": [["id": "pier", "label": value], ["id": "home", "label": "Home"]],
          ],
          [
            "id": "test-model", "title": "Model", "kind": "searchablePicker", "value": "pier",
            "options": [["id": "pier", "label": value], ["id": "home", "label": "Home"]],
          ],
        ],
      ]))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 2400))
    let parent = UIViewController()
    window.rootViewController = parent
    parent.addChild(page)
    parent.setOverrideTraitCollection(
      UITraitCollection(preferredContentSizeCategory: size), forChild: page)
    page.view.frame = window.bounds
    parent.view.addSubview(page.view)
    page.didMove(toParent: parent)
    window.isHidden = false
    addTeardownBlock { @MainActor in window.isHidden = true }
    let table = try XCTUnwrap(page.tableView)
    table.reloadData()
    table.layoutIfNeeded()
    return table
  }

  private func cell(_ table: UITableView, _ row: Int) throws -> UITableViewCell {
    let cell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: row, section: 0)))
    cell.layoutIfNeeded()
    return cell
  }

  private func all<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
    view.subviews.flatMap { (($0 as? View).map { [$0] } ?? []) + all(type, in: $0) }
  }

  /// The label that says [text], but for a button's own.
  private func label(_ text: String, in cell: UITableViewCell) -> UILabel? {
    all(UILabel.self, in: cell).first {
      !$0.isHidden && !isInsideButton($0)
        && ($0.attributedText?.string ?? $0.text ?? "").hasPrefix(text)
    }
  }

  /// A button may keep its title in a view of its own.
  private func isInsideButton(_ view: UIView) -> Bool {
    sequence(first: view, next: \.superview).contains { $0 is UIButton }
  }

  func testValuesStandBesideTheirWordsAtTheUsualSizes() throws {
    for size in [UIContentSizeCategory.large, .extraExtraExtraLarge] {
      let table = try page(at: size)
      for row in 0...1 {
        XCTAssertTrue(try cell(table, row).accessoryView is UIDatePicker)
      }
      XCTAssertNil(label(value, in: try cell(table, 2)))
    }
  }

  func testDatesAndTimesStandUnderTheirWordsAtTheAccessibilitySizes() throws {
    let table = try page(at: .accessibilityExtraExtraExtraLarge)
    for row in 0...1 {
      let cell = try cell(table, row)
      XCTAssertNil(cell.accessoryView)
      let picker = try XCTUnwrap(all(UIDatePicker.self, in: cell).first)
      let words = try XCTUnwrap(all(UIListContentView.self, in: cell).first)
      let (at, above) = (
        picker.convert(picker.bounds, to: cell), words.convert(words.bounds, to: cell)
      )
      XCTAssertGreaterThanOrEqual(at.minY, above.maxY - 1)
      XCTAssertGreaterThanOrEqual(at.minX, 0)
      XCTAssertLessThanOrEqual(at.maxX, cell.bounds.width)
      XCTAssertEqual(picker.accessibilityLabel, row == 0 ? "Start Date" : "Start Time")
    }
  }

  func testAPopUpValueStandsWholeUnderItsTitleAtTheAccessibilitySizes() throws {
    let cell = try cell(try page(at: .accessibilityExtraExtraExtraLarge), 2)
    let title = try XCTUnwrap(label("Calendar", in: cell))
    let shown = try XCTUnwrap(label(value, in: cell))
    let (at, above) = (
      shown.convert(shown.bounds, to: cell), title.convert(title.bounds, to: cell)
    )
    XCTAssertGreaterThanOrEqual(at.minY, above.maxY - 1)
    let needed = shown.sizeThatFits(
      CGSize(width: shown.bounds.width, height: .greatestFiniteMagnitude))
    XCTAssertLessThanOrEqual(needed.height, shown.bounds.height + 1)
    let button = try XCTUnwrap(all(UIButton.self, in: cell).first)
    XCTAssertEqual(button.accessibilityLabel, "Calendar")
    XCTAssertEqual(button.accessibilityValue, value)
    XCTAssertTrue(button.showsMenuAsPrimaryAction)
  }
}
