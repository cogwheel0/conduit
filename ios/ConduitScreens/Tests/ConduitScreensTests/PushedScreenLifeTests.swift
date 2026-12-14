import XCTest

@testable import ConduitScreens

final class PushedScreenLifeTests: XCTestCase {
  private typealias Event = (inout PushedScreenLife) -> PushedScreenLife.Action

  private let appeared: Event = { $0.appeared() }
  private let screenShown: Event = { $0.screenShown() }
  private let back: Event = { $0.backAtFirstPage() }
  private let close: Event = { $0.close() }
  private let ended: Event = { $0.ended() }
  private let swipe: Event = { $0.backSwipeBegan() }
  private let swipeCancelled: Event = { $0.backSwipeCancelled() }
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

  // Flutter or the screen may ask the stack to go while a back swipe runs.
  // Nothing pops under the finger; what was asked for is done once the swipe
  // settles, and the route change wins.
  func testWhatIsAskedDuringABackSwipeIsDoneOnceItSettles() {
    let cases: [(String, [Event], [PushedScreenLife.Action])] = [
      ("a close, the swipe completes",
        [appeared, screenShown, swipe, close, back],
        [.push, .nothing, .nothing, .nothing, .remove(.closed)]),
      ("a close, the swipe is cancelled",
        [appeared, screenShown, swipe, close, swipeCancelled, back],
        [.push, .nothing, .nothing, .nothing, .popAtOnce, .remove(.closed)]),
      ("a hand-back, the swipe is cancelled",
        [appeared, screenShown, swipe, handBack(.openChat("chat-1")), swipeCancelled, back],
        [.push, .nothing, .nothing, .nothing, .popAnimated, .remove(.openChat("chat-1"))]),
      ("a hand-back, the swipe completes",
        [appeared, screenShown, swipe, handBack(.shareChat("chat-2")), back],
        [.push, .nothing, .nothing, .nothing, .remove(.shareChat("chat-2"))]),
      ("a hand-back then a close, the swipe is cancelled",
        [appeared, screenShown, swipe, handBack(.openChat("chat-1")), close, swipeCancelled, back],
        [.push, .nothing, .nothing, .nothing, .nothing, .popAtOnce, .remove(.openChat("chat-1"))]),
      ("nothing asked, the swipe is cancelled, then Back",
        [appeared, screenShown, swipe, swipeCancelled, back],
        [.push, .nothing, .nothing, .nothing, .remove(.closed)]),
      // Gone with its window under the finger: a late cancellation brings
      // nothing back.
      ("a close, the scene ends, the swipe is cancelled",
        [appeared, screenShown, swipe, close, ended, swipeCancelled, back],
        [.push, .nothing, .nothing, .nothing, .remove(.closed), .nothing, .nothing]),
    ]
    for (name, events, actions) in cases {
      XCTAssertEqual(run(events), actions, name)
    }
  }

  func testThePageUnderRestsBackByAShareOfTheWidthItHasNow() {
    // Portrait, then the same phone turned: the offset follows the width.
    XCTAssertEqual(PushedScreenLife.coveredOffset(width: 402, rightToLeft: false), -120.6, accuracy: 0.01)
    XCTAssertEqual(PushedScreenLife.coveredOffset(width: 874, rightToLeft: false), -262.2, accuracy: 0.01)
    // A right-to-left push comes from the left, and the page goes right.
    XCTAssertEqual(PushedScreenLife.coveredOffset(width: 402, rightToLeft: true), 120.6, accuracy: 0.01)
  }

  func testACancelledBackSwipeKeepsTheScreen() {
    // UIKit shows the screen again; the stack stays.
    let actions = run([appeared, screenShown, screenShown, handBack(.openChat("chat-1")), back])
    XCTAssertEqual(actions, [.push, .nothing, .nothing, .popAnimated, .remove(.openChat("chat-1"))])
  }
}
