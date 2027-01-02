import UIKit
import XCTest

@testable import Runner

/// What VoiceOver is given of each kind of row: where it stops, in which order, what it
/// says there and what can be done. UIKit's own words come only with VoiceOver on, so this
/// looks at what the rows set themselves.
@MainActor
final class NativeSheetVoiceOverTests: XCTestCase {
  private var window: UIWindow?
  private var changed: [(id: String, value: Any?)] = []

  override func tearDown() {
    window?.isHidden = true
    window = nil
    changed = []
    super.tearDown()
  }

  private func show(
    _ controller: UITableViewController?,
    at size: UIContentSizeCategory = .large
  ) throws -> UITableView {
    let page = try XCTUnwrap(controller)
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
    self.window = window
    let table = try XCTUnwrap(page.tableView)
    table.reloadData()
    table.layoutIfNeeded()
    return table
  }

  private func page(
    _ items: [[String: Any]],
    busy: Bool = false,
    reorders: Bool = false,
    at size: UIContentSizeCategory = .large
  ) throws -> UITableView {
    var section: [String: Any] = ["items": items]
    if reorders { section["reorderActionId"] = "test-order" }
    return try show(
      makeNativeDetailPageForTesting(
        ["id": "test-page", "title": "Page", "busy": busy, "sections": [section]],
        onControlChanged: { [weak self] id, value in self?.changed.append((id, value)) }),
      at: size)
  }

  private func cell(_ table: UITableView, _ row: Int = 0) throws -> UITableViewCell {
    try XCTUnwrap(table.cellForRow(at: IndexPath(row: row, section: 0)))
  }

  /// Where VoiceOver stops in [cell]: its parts, or the row itself.
  private func stops(_ cell: UITableViewCell) -> [UIView] {
    cell.isAccessibilityElement ? [cell] : cell.accessibilityElements as? [UIView] ?? []
  }

  private func stop(_ cell: UITableViewCell) throws -> UIView {
    let all = stops(cell)
    XCTAssertEqual(all.count, 1)
    return try XCTUnwrap(all.first)
  }

  private let choice: [String: Any] = [
    "title": "Repeat", "subtitle": "How often", "value": "daily",
    "options": [["id": "never", "label": "Never"], ["id": "daily", "label": "Every Day"]],
  ]

  private func item(_ kind: String, _ more: [String: Any]) -> [String: Any] {
    more.merging(["id": "test-\(kind)", "kind": kind]) { _, kind in kind }
  }

  func testAChoiceIsOneStopWithItsValue() throws {
    for kind in ["segment", "dropdown"] {
      for size in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
        let stop = try stop(try cell(try page([item(kind, choice)], at: size)))
        XCTAssertTrue(stop is UIButton, kind)
        XCTAssertEqual(stop.accessibilityLabel, "Repeat", kind)
        XCTAssertEqual(stop.accessibilityValue, "Every Day", kind)
        XCTAssertEqual(stop.accessibilityHint, "How often", kind)
      }
    }
  }

  func testASwitchStandsForItsWholeRow() throws {
    let switched = item(
      "toggle",
      [
        "title": "Sounds", "subtitle": "With a new answer", "value": true,
        "rowActions": [["id": "test-remove", "label": "Remove"]],
      ])
    let row = try cell(try page([switched]))
    let toggle = try XCTUnwrap(try stop(row) as? UISwitch)
    XCTAssertTrue(toggle.isOn)
    XCTAssertEqual(toggle.accessibilityLabel, "Sounds")
    XCTAssertEqual(toggle.accessibilityHint, "With a new answer")
    XCTAssertEqual(toggle.accessibilityCustomActions?.map(\.name), ["Remove"])
    XCTAssertEqual(
      toggle.accessibilityFrame,
      UIAccessibility.convertToScreenCoordinates(row.bounds, in: row))
    let own = UIAccessibility.convertToScreenCoordinates(toggle.bounds, in: toggle)
    XCTAssertTrue(own.contains(toggle.accessibilityActivationPoint))
  }

  func testADateIsOneStopAtEverySize() throws {
    let day = item("date", ["title": "Start Date", "value": "2027-01-02T08:00:00"])
    for size in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
      let picker = try stop(try cell(try page([day], at: size)))
      XCTAssertTrue(picker is UIDatePicker)
      XCTAssertEqual(picker.accessibilityLabel, "Start Date")
    }
  }

  func testAFieldComesBeforeWhatIsSaidOfIt() throws {
    for kind in ["textField", "secureTextField"] {
      let field = item(kind, ["title": "Name", "subtitle": "Seen by others", "value": "Wren"])
      let parts = stops(try cell(try page([field])))
      XCTAssertEqual(parts.count, 2)
      XCTAssertTrue(parts.first is UITextField)
      XCTAssertEqual(parts.first?.accessibilityLabel, "Name")
      XCTAssertEqual((parts.last as? UILabel)?.text, "Seen by others")
    }
    let many = item("multilineTextField", ["title": "About", "value": "Birds"])
    let only = try stop(try cell(try page([many])))
    XCTAssertTrue(only is UITextView)
    XCTAssertEqual(only.accessibilityLabel, "About")
  }

  /// A step by VoiceOver is kept, as the value under a lifted finger is.
  func testASliderHasANameAndKeepsAStep() throws {
    var speed: [String: Any] = [
      "title": "Speed", "subtitle": "Of the voice", "value": 2.0, "min": 0.0, "max": 5.0,
      "divisions": 10,
    ]
    let slider = try stop(try cell(try page([item("slider", speed)])))
    XCTAssertTrue(slider is UISlider)
    XCTAssertEqual(slider.accessibilityLabel, "Speed")
    XCTAssertEqual(slider.accessibilityHint, "Of the voice")
    XCTAssertEqual(slider.accessibilityValue, "2.00")
    slider.accessibilityIncrement()
    XCTAssertEqual(slider.accessibilityValue, "2.50")
    slider.accessibilityDecrement()
    slider.accessibilityDecrement()
    XCTAssertEqual(slider.accessibilityValue, "1.50")
    XCTAssertEqual(changed.map(\.id), Array(repeating: "test-slider", count: 3))
    XCTAssertEqual(changed.compactMap { $0.value as? Double }, [2.5, 2.0, 1.5])

    changed = []
    speed["disabled"] = true
    let resting = try stop(try cell(try page([item("slider", speed)])))
    resting.accessibilityIncrement()
    XCTAssertEqual(resting.accessibilityValue, "2.00")
    XCTAssertTrue(changed.isEmpty)
  }

  func testARowThatCannotBeUsedSaysSo() throws {
    let rows: [[String: Any]] = [
      item("navigation", ["title": "Quay"]),
      item("segment", choice),
      item("dropdown", choice),
      item("slider", ["title": "Speed", "value": 1.0, "min": 0.0, "max": 5.0]),
      item("textField", ["title": "Name", "value": "Wren"]),
      item("secureTextField", ["title": "Key", "value": "kelp"]),
      item("textField", ["title": "Mark", "value": "", "keyboard": "emoji"]),
      item("multilineTextField", ["title": "About", "value": "Birds"]),
    ]
    for (busy, disabled) in [(false, true), (true, false)] {
      let table = try page(
        rows.map { $0.merging(["disabled": disabled]) { $1 } }, busy: busy)
      for (row, item) in rows.enumerated() {
        let stop = try stop(try cell(table, row))
        // A page at work dims no row, and the row itself stays as it is.
        if busy, stop is UITableViewCell { continue }
        XCTAssertTrue(
          stop.accessibilityTraits.contains(.notEnabled), "\(item["kind"] ?? ""), busy: \(busy)")
      }
    }
    let usable = try page(rows)
    for row in rows.indices {
      XCTAssertFalse(
        try stop(try cell(usable, row)).accessibilityTraits.contains(.notEnabled))
    }

    let field = item("textField", ["title": "Name", "value": "Wren", "disabled": true])
    XCTAssertEqual((try stop(try cell(try page([field]))) as? UITextField)?.isEnabled, false)
    let many = item("multilineTextField", ["title": "About", "value": "", "disabled": true])
    XCTAssertEqual((try stop(try cell(try page([many]))) as? UITextView)?.isEditable, false)
  }

  func testARowSaysWhetherItCanBePressedAndIsChosen() throws {
    let table = try page([
      item("navigation", ["title": "Accounts", "subtitle": "Two", "checked": true]),
      item("info", ["title": "Version", "subtitle": "4.5.0"]),
    ])
    let row = try stop(try cell(table, 0))
    XCTAssertEqual(row.accessibilityLabel, "Accounts, Two")
    XCTAssertEqual(row.accessibilityTraits, [.button, .selected])
    let fact = try stop(try cell(table, 1))
    XCTAssertEqual(fact.accessibilityLabel, "Version, 4.5.0")
    XCTAssertEqual(fact.accessibilityTraits, [])
  }

  /// UIKit tells VoiceOver of a swipe's actions, and a page with handles has none. Its rows
  /// keep UIKit's elements, as the handle is one of them.
  func testRowsWithHandlesOfferTheirActions() throws {
    let address: [String: Any] = [
      "title": "Harbour", "rowActions": [["id": "test-remove", "label": "Remove"]],
    ]
    let row = try cell(try page([item("navigation", address)], reorders: true))
    XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["Remove"])
    XCTAssertNil(row.accessibilityElements)
    let plain = try cell(try page([item("navigation", address)]))
    XCTAssertNil(plain.accessibilityCustomActions)
  }

  func testTheAccountIsReadWithoutItsInitials() throws {
    let table = try show(
      makeNativeSettingsRootForTesting([
        "profile": ["displayName": "Avery", "email": "avery@example.com", "initials": "AV"],
        "profileMenuTitle": "Settings",
        "sections": [
          [
            "items": [
              [
                "id": "test-profile", "title": "Avery", "subtitle": "avery@example.com",
                "usesProfileAvatar": true,
              ],
              ["id": "test-chats", "title": "Chats"],
            ]
          ]
        ],
      ]))
    let card = try stop(try cell(table, 0))
    XCTAssertEqual(card.accessibilityLabel, "Avery, avery@example.com")
    XCTAssertEqual(card.accessibilityTraits, .button)
    XCTAssertEqual(try stop(try cell(table, 1)).accessibilityTraits, .button)
  }

  func testAModelSaysThatItIsPinnedAndOffersToPinIt() throws {
    var toggled: [String] = []
    let table = try show(
      makeNativeModelListForTesting(
        [
          "presentationId": "test-models", "title": "Choose Model", "selectedModelId": "kite",
          "allowsPinning": true, "pinTitle": "Pin", "unpinTitle": "Unpin",
          "pinnedModelIds": ["wren"],
          "models": [
            ["id": "wren", "name": "Wren", "subtitle": "harbour", "tags": ["d", "c", "b", "a"]],
            ["id": "kite", "name": "Kite"],
          ],
        ],
        onTogglePin: { toggled.append($0) }))
    let pinned = try stop(try cell(table, 0))
    let words = try XCTUnwrap(pinned.accessibilityLabel)
    // The last word is in the language of the simulator.
    XCTAssertTrue(words.hasPrefix("Wren, harbour, a, b, c, d, "), words)
    XCTAssertEqual(pinned.accessibilityTraits, .button)
    XCTAssertEqual(pinned.accessibilityCustomActions?.map(\.name), ["Unpin"])
    let chosen = try stop(try cell(table, 1))
    XCTAssertEqual(chosen.accessibilityLabel, "Kite")
    XCTAssertEqual(chosen.accessibilityTraits, [.button, .selected])

    let pin = try XCTUnwrap(chosen.accessibilityCustomActions?.first)
    XCTAssertEqual(pin.name, "Pin")
    XCTAssertEqual(pin.actionHandler?(pin), true)
    XCTAssertEqual(toggled, ["kite"])
    table.layoutIfNeeded()
    let now = try stop(try cell(table, 1))
    XCTAssertEqual(now.accessibilityCustomActions?.map(\.name), ["Unpin"])
  }
}
