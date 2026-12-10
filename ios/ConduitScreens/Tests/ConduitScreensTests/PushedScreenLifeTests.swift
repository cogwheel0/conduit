import XCTest

@testable import ConduitScreens

final class PushedScreenLifeTests: XCTestCase {
  private typealias Event = (inout PushedScreenLife) -> PushedScreenLife.Action

  private let appeared: Event = { $0.appeared() }
  private let screenShown: Event = { $0.screenShown() }
  private let back: Event = { $0.backAtFirstPage() }
  private let close: Event = { $0.close() }
  private let ended: Event = { $0.ended() }
  private func handBack(_ exit: PushedScreenExit) -> Event { { $0.handBack(exit) } }

  /// Runs `events` from a new stack and returns each action.
  private func run(_ events: [Event]) -> [PushedScreenLife.Action] {
    var life = PushedScreenLife()
    return events.map { $0(&life) }
  }

  func testEveryWayOutRemovesTheStackOnceAndSaysHow() {
    let cases: [(String, [Event], PushedScreenExit)] = [
      // The stack shows its first page as it appears, before the push.
      ("back button or swipe", [back, appeared, screenShown, back], .closed),
      ("open a chat", [appeared, screenShown, handBack(.openChat("chat-1")), back],
        .openChat("chat-1")),
      ("share a chat", [appeared, screenShown, handBack(.shareChat("chat-2")), back],
        .shareChat("chat-2")),
      ("route change while shown", [appeared, screenShown, close, back], .closed),
      ("route change before the push", [close], .closed),
      ("route change while sliding in", [appeared, close, screenShown, back], .closed),
      ("route change after a hand-back", [
        appeared, screenShown, handBack(.openChat("chat-1")), close, back,
      ], .openChat("chat-1")),
      ("scene end while shown", [appeared, screenShown, ended], .closed),
      ("scene end after a hand-back", [
        appeared, screenShown, handBack(.shareChat("chat-2")), ended,
      ], .shareChat("chat-2")),
      ("scene end before it appeared", [ended], .closed),
    ]
    for (name, events, exit) in cases {
      // Whatever comes after, nothing more happens.
      let actions = run(events + [back, close, ended, appeared, screenShown])
      let removals = actions.filter { if case .remove = $0 { true } else { false } }
      XCTAssertEqual(removals, [.remove(exit)], name)
      XCTAssertEqual(actions.prefix(events.count).last, .remove(exit), name)
    }
  }

  func testPushesOnlyOnceItHasAppeared() {
    XCTAssertEqual(run([back, back, appeared, appeared]), [.nothing, .nothing, .push, .nothing])
  }

  func testAPopIsAnimatedOnlyForAHandBack() {
    XCTAssertEqual(
      run([appeared, screenShown, handBack(.openChat("chat-1"))]).last, .popAnimated)
    XCTAssertEqual(run([appeared, screenShown, close]).last, .popAtOnce)
    // Asked while sliding in: popped without the slide once it is shown.
    XCTAssertEqual(run([appeared, close, screenShown]).suffix(2), [.nothing, .popAtOnce])
  }

  func testAHandBackCountsOnlyWhileTheScreenIsShown() {
    XCTAssertEqual(run([handBack(.openChat("chat-1"))]), [.nothing])
    XCTAssertEqual(run([appeared, handBack(.openChat("chat-1"))]).last, .nothing)
    // A second pick while it goes back does not replace the first.
    XCTAssertEqual(
      run([
        appeared, screenShown, handBack(.openChat("chat-1")), handBack(.shareChat("chat-2")),
        back,
      ]).last, .remove(.openChat("chat-1")))
    // Nothing to hand back.
    XCTAssertEqual(run([appeared, screenShown, handBack(.closed)]).last, .nothing)
  }

  func testACancelledBackSwipeKeepsTheScreen() {
    // UIKit shows the screen again; the stack stays.
    let actions = run([appeared, screenShown, screenShown, handBack(.openChat("chat-1")), back])
    XCTAssertEqual(actions, [.push, .nothing, .nothing, .popAnimated, .remove(.openChat("chat-1"))])
  }
}
