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

extension DrawerMotionTests {
  func testThePageIsPushedAsideWithThePanel() {
    // As the sliding Flutter sidebar pushes its page: by the panel's width,
    // toward the trailing edge, the leading one right to left.
    XCTAssertEqual(DrawerMotion(width: 300, rightToLeft: false).pageOffset(at: 0.5), 150)
    XCTAssertEqual(DrawerMotion(width: 300, rightToLeft: true).pageOffset(at: 0.5), -150)
    XCTAssertEqual(DrawerMotion(width: 300, rightToLeft: false).pageOffset(at: 0), 0)
  }

  func testThePagesCornersVeilAndEdgeComeUpWithTheDrawer() {
    // `_kPushedContent…` in responsive_drawer_layout.dart: the screen's
    // corner radius, a veil to half, a hairline edge to 12 %.
    XCTAssertEqual(
      DrawerMotion.pageFrame(at: 1, cornerRadius: 55),
      DrawerPageFrame(cornerRadius: 55, veilAlpha: 0.5, edgeAlpha: 0.12))
    XCTAssertEqual(
      DrawerMotion.pageFrame(at: 0.5, cornerRadius: 40),
      DrawerPageFrame(cornerRadius: 20, veilAlpha: 0.25, edgeAlpha: 0.06))
    XCTAssertEqual(
      DrawerMotion.pageFrame(at: 0, cornerRadius: 40),
      DrawerPageFrame(cornerRadius: 0, veilAlpha: 0, edgeAlpha: 0))
  }
}

final class DrawerSettleFeedbackTests: XCTestCase {
  func testATapMarksComingToRestOnTheOtherSideOnce() {
    var feedback = DrawerSettleFeedback()
    feedback.settling(open: true)
    // Within a point of where it heads: the tap comes then, not at rest.
    XCTAssertFalse(feedback.moved(distanceToTarget: 12))
    XCTAssertTrue(feedback.moved(distanceToTarget: 0.8))
    XCTAssertFalse(feedback.moved(distanceToTarget: 0), "once")
    feedback.settling(open: false)
    XCTAssertTrue(feedback.moved(distanceToTarget: 0))
  }

  func testNoTapWhenItSettlesWhereItAlreadyRested() {
    var feedback = DrawerSettleFeedback()
    // A drag that went nowhere settles closed, where it began.
    feedback.settling(open: false)
    XCTAssertFalse(feedback.moved(distanceToTarget: 0))
    // Caught on its way out by a finger: no tap until it settles again.
    feedback.settling(open: true)
    feedback.interrupted()
    XCTAssertFalse(feedback.moved(distanceToTarget: 0))
    feedback.settling(open: true)
    XCTAssertTrue(feedback.moved(distanceToTarget: 0.5))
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
