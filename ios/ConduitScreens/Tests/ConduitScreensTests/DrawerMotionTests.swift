import XCTest

@testable import ConduitScreens

final class DrawerMotionTests: XCTestCase {
  func testPanelLeavesAStripOfThePage() {
    XCTAssertEqual(DrawerMotion.panelWidth(windowWidth: 390), 327.6, accuracy: 0.01)
    // A narrow phone keeps 48 points of the page.
    XCTAssertEqual(DrawerMotion.panelWidth(windowWidth: 320), 272)
    XCTAssertEqual(DrawerMotion.panelWidth(windowWidth: 932), 520)
  }

  func testReleaseSettlesAsTheFlutterDrawerDoes() {
    let motion = DrawerMotion(width: 300, rightToLeft: false)
    let cases: [(progress: Double, velocity: Double, open: Bool)] = [
      (0.05, 0, false),
      (0.06, 0, true),
      // Slow, back toward closed but still out: it stays open.
      (0.5, -200, true),
      // A fling goes the way it moves, wherever it is.
      (0.9, -301, false),
      (0.02, 301, true),
    ]
    for (progress, velocity, open) in cases {
      XCTAssertEqual(
        motion.settle(from: progress, velocity: velocity).open, open,
        "at \(progress), \(velocity) pt/s")
    }
  }

  func testTheSpringStartsAtTheFingersSpeed() {
    let motion = DrawerMotion(width: 300, rightToLeft: false)
    // 150 points to go at 600 points a second: four distances a second,
    // toward where it settles, either way.
    XCTAssertEqual(
      motion.settle(from: 0.5, velocity: 600), DrawerSettle(open: true, springVelocity: 4))
    XCTAssertEqual(
      motion.settle(from: 0.5, velocity: -600), DrawerSettle(open: false, springVelocity: 4))
    // Already there: nothing to carry.
    XCTAssertEqual(
      motion.settle(from: 1, velocity: 600), DrawerSettle(open: true, springVelocity: 0))
  }

  func testAnInterruptedAnimationResumesFromWhereItIs() {
    for rightToLeft in [false, true] {
      let motion = DrawerMotion(width: 300, rightToLeft: rightToLeft)
      // Caught 120 points short of open, sliding in from its edge.
      let caught = motion.progress(atOffset: motion.offset(at: 0.6))
      XCTAssertEqual(caught, 0.6, accuracy: 1e-9)
      XCTAssertEqual(abs(motion.offset(at: caught)), 120, accuracy: 1e-9)
      // The finger then moves 30 points back toward its edge.
      let back = motion.towardOpen(rightToLeft ? 30 : -30)
      XCTAssertEqual(motion.progress(from: caught, translation: back), 0.5, accuracy: 1e-9)
      // It never goes past either end.
      XCTAssertEqual(motion.progress(from: caught, translation: 400), 1)
      XCTAssertEqual(motion.progress(atOffset: rightToLeft ? 900 : -900), 0)
    }
  }
}

final class DrawerPresentationTests: XCTestCase {
  func testTheButtonSlidesItInOncePresented() {
    var presentation = DrawerPresentation()
    XCTAssertEqual(presentation.didPresent(opening: true), .open)
    // Presented for a drag, it follows the drag instead.
    var dragged = DrawerPresentation()
    XCTAssertEqual(dragged.didPresent(opening: false), .stay)
  }

  func testACloseAskedBeforeItWasPresentedIsNotUndone() {
    var presentation = DrawerPresentation()
    presentation.askClose()
    XCTAssertFalse(presentation.mayOpen)
    XCTAssertEqual(presentation.didPresent(opening: true), .stay)
  }

  func testADrawerThatCameToRestClosedBeforeItWasPresentedGoesOnceItIs() {
    var presentation = DrawerPresentation()
    presentation.askClose()
    XCTAssertFalse(presentation.didClose(), "not presented yet: nothing to dismiss")
    XCTAssertEqual(presentation.didPresent(opening: true), .dismiss)
    // Presented first, it goes at once.
    var presented = DrawerPresentation()
    _ = presented.didPresent(opening: false)
    XCTAssertTrue(presented.didClose())
  }

  func testAFingerThatCatchesAnAskedCloseStillLetsItComeToRestClosed() {
    var presentation = DrawerPresentation()
    _ = presentation.didPresent(opening: true)
    let toOpen = DrawerSettle(open: true, springVelocity: 3)
    XCTAssertEqual(presentation.release(toOpen), toOpen, "no close asked: the finger decides")
    // A route change, a committed hand-off or Close asked it to go.
    presentation.askClose()
    XCTAssertEqual(presentation.release(toOpen), DrawerSettle(open: false, springVelocity: 0))
    let toClosed = DrawerSettle(open: false, springVelocity: 2)
    XCTAssertEqual(presentation.release(toClosed), toClosed, "followed on its way out, it keeps its speed")
  }
}
