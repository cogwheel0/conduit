import UIKit
import XCTest

@testable import Runner

/// A sheet that would lose what was changed in it asks first, however it is closed.
@MainActor
final class NativeSheetCloseTests: XCTestCase {
  private var window: UIWindow?
  private var closed = 0

  override func tearDown() {
    window?.isHidden = true
    window = nil
    super.tearDown()
  }

  /// The form Edit Folder shows, in a sheet of its own.
  private func form(asks: Bool = true) throws -> (UITableViewController, NativeSheetNavigationController) {
    var payload: [String: Any] = [
      "id": "form", "title": "Edit Folder", "confirmActionId": "save",
      "items": [["id": "name", "title": "Name", "kind": "textField", "value": "Chart loft"]],
    ]
    if asks {
      payload["discardTitle"] = "Discard changes?"
      payload["discardMessage"] = "They are not saved."
      payload["discardConfirmLabel"] = "Discard"
      payload["discardCancelLabel"] = "Keep Editing"
    }
    let page = try XCTUnwrap(
      makeNativeDetailPageForTesting(payload, onClose: { [unowned self] in closed += 1 }))
    let sheet = NativeSheetNavigationController(rootViewController: page)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
    window.rootViewController = sheet
    window.isHidden = false
    window.layoutIfNeeded()
    self.window = window
    return (page, sheet)
  }

  private func type(_ text: String, on page: UITableViewController) throws {
    let cell = try XCTUnwrap(page.tableView.cellForRow(at: IndexPath(row: 0, section: 0)))
    let field = try XCTUnwrap(field(in: cell))
    field.text = text
    field.sendActions(for: .editingChanged)
  }

  private func field(in view: UIView) -> UITextField? {
    view as? UITextField ?? view.subviews.lazy.compactMap { self.field(in: $0) }.first
  }

  private func pressClose(on page: UITableViewController) throws {
    let close = try XCTUnwrap(page.navigationItem.leftBarButtonItem?.primaryAction)
    close.performWithSender(nil, target: nil)
  }

  func testCloseAsksWhereTextWasTyped() throws {
    let (page, sheet) = try form()
    try type("Chart loft east", on: page)
    try pressClose(on: page)
    XCTAssertEqual(closed, 0)
    XCTAssertEqual((sheet.presentedViewController as? UIAlertController)?.title, "Discard changes?")
  }

  func testCloseClosesWhereNothingWouldBeLost() throws {
    let (page, sheet) = try form()
    try type("Chart loft east", on: page)
    try type("Chart loft", on: page)
    try pressClose(on: page)
    XCTAssertEqual(closed, 1)
    XCTAssertNil(sheet.presentedViewController)
  }

  func testAPageWithoutAQuestionClosesAtOnce() throws {
    let (page, sheet) = try form(asks: false)
    try type("Chart loft east", on: page)
    sheet.changedValues.set("anchor", for: "icon", over: "star")
    try pressClose(on: page)
    XCTAssertEqual(closed, 1)
  }

  /// An icon, say, that is chosen on a page over the form.
  func testAValueChosenOnAnotherPageIsAskedForByTheForm() {
    let form = AskingPage()
    let sheet = NativeSheetNavigationController(rootViewController: form)
    sheet.askBeforeClosing { self.closed += 1 }
    XCTAssertEqual(closed, 1)

    sheet.changedValues.set("anchor", for: "icon", over: "star")
    sheet.askBeforeClosing { self.closed += 1 }
    XCTAssertEqual(closed, 1)
    form.leave?()
    XCTAssertEqual(closed, 2)
    XCTAssertTrue(form.dropped)
    XCTAssertNil(sheet.guardingClosePage)
  }

  func testTheValueThatIsChosenAlreadyIsNoChange() {
    for before in ["star", nil] {
      let sheet = NativeSheetNavigationController(rootViewController: AskingPage())
      sheet.changedValues.set(before, for: "icon", over: before)
      sheet.askBeforeClosing { self.closed += 1 }
    }
    XCTAssertEqual(closed, 2)
  }

  func testTheFirstValueChosenAgainIsNoChange() {
    for first in ["star", nil] {
      let sheet = NativeSheetNavigationController(rootViewController: AskingPage())
      sheet.changedValues.set("anchor", for: "icon", over: first)
      sheet.changedValues.set("boat", for: "icon", over: "anchor")
      XCTAssertNotNil(sheet.guardingClosePage)
      sheet.changedValues.set(true, for: "shared", over: false)
      sheet.changedValues.set(first, for: "icon", over: "boat")
      XCTAssertNotNil(sheet.guardingClosePage)
      sheet.changedValues.set(false, for: "shared", over: true)
      sheet.askBeforeClosing { self.closed += 1 }
    }
    XCTAssertEqual(closed, 2)
  }
}

/// A form that keeps its question to itself.
private final class AskingPage: UIViewController, NativeSheetLeaveGuarding {
  var leave: (() -> Void)?
  var dropped = false
  let blocksLeaving = false
  let asksBeforeDiscarding = true
  let holdsUnfinishedText = false
  let holdsChanges = false

  func askBeforeLeaving(always: Bool, then leave: @escaping () -> Void) {
    always ? self.leave = leave : leave()
  }

  func dropUnsavedChanges() { dropped = true }
}
