import XCTest

@testable import ConduitScreens

final class ChatPageLifeTests: XCTestCase {
  private typealias Event = (inout ChatPageLife) -> ChatPageLife.Action

  private func start(stackUp: Bool) -> Event { { $0.start(stackUp: stackUp) } }
  private let stackGone: Event = { $0.stackGone() }
  private func leave(stepAside: Bool) -> Event { { $0.leave(stepAside: stepAside) } }
  private let slid: Event = { $0.slid() }
  private let ended: Event = { $0.ended() }

  private func run(_ events: [Event]) -> [ChatPageLife.Action] {
    var life = ChatPageLife()
    return events.map { $0(&life) }
  }

  func testEveryWayOutTakesThePageAwayOnce() {
    let cases: [(String, [Event], [ChatPageLife.Action])] = [
      ("a leave", [start(stackUp: false), leave(stepAside: false)], [.add, .remove]),
      ("a step aside slides first",
        [start(stackUp: false), leave(stepAside: true), slid], [.add, .slide, .remove]),
      ("the scene ends", [start(stackUp: false), ended], [.add, .remove]),
      ("the scene ends while it slides",
        [start(stackUp: false), leave(stepAside: true), ended, slid],
        [.add, .slide, .remove, .nothing]),
      ("a leave while it waits for a pushed screen",
        [start(stackUp: true), leave(stepAside: true)], [.nothing, .remove]),
      ("the scene ends while it waits", [start(stackUp: true), ended], [.nothing, .remove]),
    ]
    for (name, events, actions) in cases {
      // Whatever comes after, nothing more happens.
      let all = run(events + [leave(stepAside: false), leave(stepAside: true), slid, ended, stackGone])
      XCTAssertEqual(Array(all.prefix(events.count)), actions, name)
      XCTAssertEqual(all.filter { $0 == .remove }.count, 1, name)
      XCTAssertEqual(all.filter { $0 == .add }.count, actions.filter { $0 == .add }.count, name)
    }
  }

  // Nothing presented over the window holds a leave back: a sheet stays up
  // over Flutter's page, and what the page opened goes with it.
  func testALeaveNeverWaits() {
    XCTAssertEqual(run([start(stackUp: false), leave(stepAside: false)]).last, .remove)
    XCTAssertEqual(run([start(stackUp: false), leave(stepAside: true)]).last, .slide)
    // Asked again on its way, a step aside keeps sliding, and a leave
    // without one does not wait for it either.
    XCTAssertEqual(
      run([start(stackUp: false), leave(stepAside: true), leave(stepAside: false)]),
      [.add, .slide, .remove])
  }

  func testThePageWaitsForAPushedScreenToGo() {
    XCTAssertEqual(run([start(stackUp: true), stackGone, stackGone]), [.nothing, .add, .nothing])
    XCTAssertEqual(run([start(stackUp: false), stackGone]), [.add, .nothing])
  }

  func testItIsLeavingFromTheLeaveOn() {
    var life = ChatPageLife()
    _ = life.start(stackUp: false)
    XCTAssertFalse(life.isLeaving)
    _ = life.leave(stepAside: true)
    XCTAssertTrue(life.isLeaving)
    _ = life.slid()
    XCTAssertTrue(life.isLeaving)
  }
}

final class RootSlotsTests: XCTestCase {
  func testThePushedScreenThenThePageAnswerTheStatusBar() {
    XCTAssertEqual(RootSlots().onTop, .flutter)
    XCTAssertEqual(RootSlots(page: true).onTop, .page)
    XCTAssertEqual(RootSlots(page: true, drawer: true).onTop, .page, "the drawer never owns it")
    XCTAssertEqual(RootSlots(stack: true).onTop, .stack)
  }

  // A key or a touch that falls out of a sheet the root presents goes on to
  // Flutter only while no native screen is up: one is never passed on.
  func testWhatFallsOutReachesFlutterOnlyWithNothingNativeUp() {
    XCTAssertTrue(RootSlots().fallOutReachesFlutter)
    for slots in [RootSlots(page: true), RootSlots(stack: true), RootSlots(drawer: true)] {
      XCTAssertFalse(slots.fallOutReachesFlutter, "\(slots)")
    }
  }

  func testTheDrawerOpensOverThePageButNotOverAPushedScreenOrASheet() {
    XCTAssertTrue(RootSlots().mayOpenDrawer(presented: false))
    XCTAssertTrue(RootSlots(page: true).mayOpenDrawer(presented: false))
    XCTAssertFalse(RootSlots(page: true).mayOpenDrawer(presented: true))
    XCTAssertFalse(RootSlots(drawer: true).mayOpenDrawer(presented: false))
    XCTAssertFalse(RootSlots(stack: true).mayOpenDrawer(presented: false))
  }

  func testAScreenIsPushedOnlyOverFlutterAlone() {
    XCTAssertTrue(RootSlots().mayPush(presented: false))
    XCTAssertFalse(RootSlots().mayPush(presented: true))
    for slots in [RootSlots(page: true), RootSlots(stack: true), RootSlots(drawer: true)] {
      XCTAssertFalse(slots.mayPush(presented: false), "\(slots)")
    }
  }
}
