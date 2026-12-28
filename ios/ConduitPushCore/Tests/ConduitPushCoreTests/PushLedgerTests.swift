import XCTest

@testable import ConduitPushCore

final class PushLedgerTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = try temporaryDirectory()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  func testTheFirstClaimWinsAndLaterClaimsLose() throws {
    let ledger = PushLedger(directory: directory)

    XCTAssertTrue(try ledger.claim("owui:a|chat:1:1", localNotificationId: "7"))
    XCTAssertFalse(try ledger.claim("owui:a|chat:1:1", localNotificationId: "8"))
    XCTAssertFalse(try ledger.claim("owui:a|chat:1:1", localNotificationId: nil))
    XCTAssertTrue(try ledger.claim("owui:b|chat:1:1", localNotificationId: nil))
    XCTAssertEqual(ledger.entries()["owui:a|chat:1:1"]?.localNotificationId, "7")
  }

  func testAPushClaimsAFreshKey() throws {
    let ledger = PushLedger(directory: directory)

    XCTAssertEqual(try ledger.claimForPush("k"), .claimed)
    XCTAssertEqual(try ledger.claimForPush("k"), .duplicate)
    XCTAssertFalse(try ledger.claim("k", localNotificationId: "1"))
  }

  func testAPushReplacesALocalNotificationOnce() throws {
    let ledger = PushLedger(directory: directory)
    XCTAssertTrue(try ledger.claim("k", localNotificationId: "42"))

    XCTAssertEqual(try ledger.claimForPush("k"), .replacesLocal("42"))
    XCTAssertEqual(try ledger.claimForPush("k"), .duplicate)
    XCTAssertEqual(ledger.entries()["k"]?.localNotificationId, "42")
    XCTAssertEqual(ledger.entries()["k"]?.pushDelivered, true)
  }

  func testTheAppsSecondClaimFindsAPushThatTookOver() throws {
    let ledger = PushLedger(directory: directory)
    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: "42"), .claimed)
    // Posted, and no push yet: nothing to remove.
    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: "42"), .taken)

    // The extension took over, perhaps before the app posted its copy.
    XCTAssertEqual(try ledger.claimForPush("k"), .replacesLocal("42"))

    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: "42"), .supersededByPush("42"))
    XCTAssertFalse(try ledger.claim("k", localNotificationId: "42"))
    // Only the app's own id is told to go.
    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: "43"), .taken)
    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: nil), .taken)
  }

  /// Claims `key` before and after the reminder is handed over, as the app
  /// does.
  private func handOver(_ key: String, _ id: String, _ alertsAt: Date, in ledger: PushLedger) throws {
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: id, alertsAt: alertsAt))
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: id, alertsAt: alertsAt))
  }

  func testAPushAlertsForAReminderTheSystemNeverGot() throws {
    var now = Date(timeIntervalSince1970: 1_000)
    let ledger = PushLedger(directory: directory, now: { now })
    let alertsAt = now.addingTimeInterval(600)
    for key in ["pushed", "reopened"] {
      XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "7", alertsAt: alertsAt))
    }

    // The app was stopped before it handed the reminder over.
    now = alertsAt.addingTimeInterval(60)
    let later = PushLedger(directory: directory, now: { now })
    XCTAssertEqual(try later.claimForPush("pushed"), .takesOverPending("7"))
    // Not shown after all: the next push still alerts, and once only.
    XCTAssertEqual(try later.claimForPush("pushed"), .takesOverPending("7"))
    try later.whileRemovalsHeld { _ in try later.takeOverLocked("pushed") }
    XCTAssertEqual(try later.claimForPush("pushed"), .duplicate)

    // Opened again, the app reminds under a new id.
    try handOver("reopened", "9", now, in: later)
    XCTAssertEqual(try later.claimForPush("reopened"), .replacesLocal("9"))
  }

  func testAPushShownForAReminderGivenUpMeanwhileIsRecorded() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    let ledger = PushLedger(directory: directory, now: { now })
    let alertsAt = now.addingTimeInterval(600)
    XCTAssertTrue(try ledger.claimReminder("k", localNotificationId: "7", alertsAt: alertsAt))
    XCTAssertEqual(try ledger.claimForPush("k"), .takesOverPending("7"))
    // The system refused the reminder, so the app gave its claim back.
    try ledger.releaseReminder("k", localNotificationId: "7")
    try ledger.whileRemovalsHeld { _ in XCTAssertNil(try ledger.takeOverLocked("k")) }
    // A repeat of it that is not shown takes nothing back.
    try ledger.releasePushClaim("k", claimedAt: 1_000, waitingAtMost: nil)
    XCTAssertFalse(try ledger.claimReminder("k", localNotificationId: "9", alertsAt: alertsAt))
    XCTAssertEqual(try ledger.claimForPush("k"), .duplicate)
  }

  func testLedgersFromBeforePlannedCountAsHandedOver() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    try Data(#"{"k":{"claimedAt":900,"localNotificationId":"7","pushDelivered":false,"alertsAt":950}}"#.utf8)
      .write(to: directory.appendingPathComponent("ledger.json"))
    let ledger = PushLedger(directory: directory, now: { now })

    XCTAssertFalse(try ledger.claimReminder("k", localNotificationId: "9", alertsAt: now))
    XCTAssertEqual(try ledger.claimForPush("k"), .replacesLocal("7"))
  }

  func testAPushBeforeAPendingReminderAlertsAndAfterItIsPassive() throws {
    var now = Date(timeIntervalSince1970: 1_000)
    let ledger = PushLedger(directory: directory, now: { now })
    let alertsAt = now.addingTimeInterval(600)
    try handOver("pending", "7", alertsAt, in: ledger)
    try handOver("fired", "8", alertsAt, in: ledger)

    XCTAssertEqual(try ledger.claimForPush("pending"), .takesOverPending("7"))
    // Recorded only as the push is handed to iOS: until then the reminder
    // owns the start.
    XCTAssertEqual(ledger.entries()["pending"]?.pushDelivered, false)
    try ledger.whileRemovalsHeld { _ in try ledger.takeOverLocked("pending") }
    // The app's next claim finds the push alerted, and takes its reminder back.
    XCTAssertFalse(try ledger.claimReminder("pending", localNotificationId: "7", alertsAt: alertsAt))

    now = alertsAt
    XCTAssertEqual(try ledger.claimForPush("fired"), .replacesLocal("8"))
    XCTAssertEqual(try ledger.claimForPush("fired"), .duplicate)

    // A reminder due within moments may alert before it can be taken back:
    // the push leaves the alert to it, and the claim stays the reminder's.
    let soon = now.addingTimeInterval(2)
    try handOver("due", "9", soon, in: ledger)
    XCTAssertEqual(try ledger.claimForPush("due"), .reminderAlertsSoon("9"))
    XCTAssertEqual(ledger.entries()["due"]?.pushDelivered, false)
    XCTAssertTrue(try ledger.claimReminder("due", localNotificationId: "9", alertsAt: soon))
  }

  func testTheAppsOwnPendingClaimCanBeRenewedOrGivenBack() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    let ledger = PushLedger(directory: directory, now: { now })
    let later = now.addingTimeInterval(600)
    XCTAssertTrue(try ledger.claimReminder("k", localNotificationId: "7", alertsAt: later))
    // Each sync asks again for a reminder it keeps, and a replacement takes
    // the place of the one it replaces.
    XCTAssertTrue(try ledger.claimReminder("k", localNotificationId: "7", alertsAt: later))
    XCTAssertTrue(try ledger.claimReminder("k", localNotificationId: "9", alertsAt: later))

    // Not handed over: given back, so a push for that start alerts.
    try ledger.releaseReminder("k", localNotificationId: "7")
    XCTAssertNotNil(ledger.entries()["k"])
    try ledger.releaseReminder("k", localNotificationId: "9")
    XCTAssertNil(ledger.entries()["k"])
    XCTAssertEqual(try ledger.claimForPush("k"), .claimed)

    // A claim a push took over is not the app's to give back.
    XCTAssertTrue(try ledger.claimReminder("p", localNotificationId: "3", alertsAt: later))
    XCTAssertEqual(try ledger.claimForPush("p"), .takesOverPending("3"))
    try ledger.whileRemovalsHeld { _ in try ledger.takeOverLocked("p") }
    try ledger.releaseReminder("p", localNotificationId: "3")
    XCTAssertEqual(try ledger.claimForPush("p"), .duplicate)
  }

  func testAPushClaimIsNeverSupersededForTheApp() throws {
    let ledger = PushLedger(directory: directory)
    XCTAssertEqual(try ledger.claimForPush("k"), .claimed)

    XCTAssertEqual(try ledger.claimForApp("k", localNotificationId: "1"), .taken)
    XCTAssertEqual(try ledger.claimForPush("k"), .duplicate)
  }

  func testLedgersFromBeforePushDeliveredStillRead() throws {
    let now = Date().timeIntervalSince1970
    try Data(#"{"k":{"claimedAt":\#(now),"localNotificationId":"7"}}"#.utf8)
      .write(to: directory.appendingPathComponent("ledger.json"))
    let ledger = PushLedger(directory: directory)

    XCTAssertEqual(ledger.entries()["k"], PushLedger.Entry(claimedAt: now, localNotificationId: "7"))
    XCTAssertEqual(try ledger.claimForPush("k"), .replacesLocal("7"))
  }

  func testAPushDoesNotReplaceAClaimWithoutALocalNotification() throws {
    let ledger = PushLedger(directory: directory)
    XCTAssertTrue(try ledger.claim("k", localNotificationId: nil))

    XCTAssertEqual(try ledger.claimForPush("k"), .duplicate)
  }

  func testClaimsPersistAcrossInstances() throws {
    XCTAssertTrue(try PushLedger(directory: directory).claim("k", localNotificationId: "1"))

    XCTAssertEqual(try PushLedger(directory: directory).claimForPush("k"), .replacesLocal("1"))
  }

  func testEntriesExpireAfterThreeDays() throws {
    var now = Date(timeIntervalSince1970: 1_760_000_000)
    let ledger = PushLedger(directory: directory, now: { now })
    XCTAssertTrue(try ledger.claim("old", localNotificationId: nil))

    now.addTimeInterval(PushLedger.retention - 1)
    XCTAssertTrue(try ledger.claim("newer", localNotificationId: nil))
    XCTAssertEqual(try ledger.claimForPush("old"), .duplicate)

    now.addTimeInterval(2)
    XCTAssertEqual(try ledger.claimForPush("old"), .claimed)
    XCTAssertEqual(Set(ledger.entries().keys), ["newer", "old"])
  }

  func testACalendarAlertsClaimOutlastsItsReminder() throws {
    // The app claims an occurrence when it schedules the reminder, up to
    // fourteen days ahead; a push for it must still find that claim.
    var now = Date(timeIntervalSince1970: 1_760_000_000)
    let ledger = PushLedger(directory: directory, now: { now })
    let key = "owui:a|calendar:e:1"
    XCTAssertTrue(try ledger.claim(key, localNotificationId: "7"))

    now.addTimeInterval(PushLedger.calendarRetention - 1)
    XCTAssertEqual(try ledger.claimForPush(key), .replacesLocal("7"))
    now.addTimeInterval(2)
    XCTAssertEqual(try ledger.claimForPush(key), .claimed)
    XCTAssertGreaterThan(PushLedger.calendarRetention, 14 * 24 * 60 * 60)
  }

  func testAnUnreadableLedgerStartsEmpty() throws {
    try Data("not json".utf8).write(to: directory.appendingPathComponent("ledger.json"))

    XCTAssertEqual(try PushLedger(directory: directory).claimForPush("k"), .claimed)
  }

  func testConcurrentClaimsFromSeparateHandlesHaveOneWinner() throws {
    // Each ledger opens its own lock descriptor, as the app and the
    // extension do, so this exercises the flock rather than a mutex.
    let attempts = 64
    for round in 0..<5 {
      let key = "race-\(round)"
      let results = ConcurrentResults()
      DispatchQueue.concurrentPerform(iterations: attempts) { index in
        let ledger = PushLedger(directory: directory)
        let won: Bool
        if index.isMultiple(of: 2) {
          won = (try? ledger.claimForPush(key)) == .claimed
        } else {
          won = (try? ledger.claim(key, localNotificationId: nil)) == true
        }
        results.append(won)
      }
      XCTAssertEqual(results.values.count, attempts)
      XCTAssertEqual(results.values.filter { $0 }.count, 1, key)
    }
    XCTAssertEqual(PushLedger(directory: directory).entries().count, 5)
  }
}

private final class ConcurrentResults {
  private let lock = NSLock()
  private var storage: [Bool] = []

  func append(_ value: Bool) {
    lock.lock()
    storage.append(value)
    lock.unlock()
  }

  var values: [Bool] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }
}
