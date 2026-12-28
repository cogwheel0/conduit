import Darwin
import XCTest

@testable import ConduitPushCore

private struct NoDelivery: Error {}

extension PushReceiver {
  /// Publishes a push that replaces nothing of the app's.
  fileprivate func publication(_ delivery: PushDelivery, _ show: @escaping () -> Void) -> PushPublication {
    publication(delivery, removeLocal: { XCTFail("removed \($0)") }, take: { show })
  }

  fileprivate func publish(_ delivery: PushDelivery, _ show: @escaping () -> Void) -> Bool {
    publication(delivery, show) == .handedOver
  }
}

extension PushExpiryContent {
  fileprivate func handOver(
    through receiver: PushReceiver?, waitingAtMost wait: TimeInterval = 0.5, _ show: @escaping (Content) -> Void
  ) {
    handOver(
      through: receiver, waitingAtMost: wait, removeLocal: { XCTFail("removed \($0)") }, take: { show })
  }
}

final class PushReceiverTests: XCTestCase {
  private var directory: URL!
  private var storage: MemorySecretStorage!
  private var keys: PushKeyStore!
  private var configStore: PushConfigStore!
  private var ledger: PushLedger!
  private var receiver: PushReceiver!

  override func setUpWithError() throws {
    directory = try temporaryDirectory()
    storage = MemorySecretStorage()
    keys = PushKeyStore(storage: storage)
    configStore = PushConfigStore(directory: directory)
    ledger = PushLedger(directory: directory)
    receiver = PushReceiver(keys: keys, configStore: configStore, ledger: ledger)
  }

  private func temporaryDirectory() throws -> URL {
    let url = try ConduitPushCoreTests.temporaryDirectory()
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  /// Stores the vector's key under its sid and scope, as the app would.
  @discardableResult
  private func subscribe(_ vector: TestVectors.Case) throws -> PushKeyRecord {
    let key = try privateKey(vector.ua_private)
    let record = PushKeyRecord(
      sid: vector.sid, scope: vector.scope, privateKey: key.rawRepresentation,
      publicKey: key.publicKey.x963Representation, authSecret: try b64u(vector.auth),
      createdAtMillis: 0)
    try keys.save(record)
    return record
  }

  private func userInfo(_ vector: TestVectors.Case) -> [AnyHashable: Any] {
    [
      "aps": [
        "alert": ["title-loc-key": "push.fallback.title", "loc-key": "push.fallback.body"],
        "mutable-content": 1, "sound": "default",
      ],
      "cp": ["v": 1, "s": vector.sid, "d": vector.body],
    ]
  }

  private func delivery(_ outcome: PushReceiveOutcome) throws -> PushDelivery {
    guard case .deliver(let delivery) = outcome else {
      XCTFail("expected a delivery, got \(outcome)")
      throw NoDelivery()
    }
    return delivery
  }

  private func repeated(_ outcome: PushReceiveOutcome) throws -> PushDelivery {
    guard case .duplicate(let delivery) = outcome else {
      XCTFail("expected a duplicate, got \(outcome)")
      throw NoDelivery()
    }
    return delivery
  }

  func testDeliversEveryVectorCase() throws {
    for vector in try TestVectors.cp1().cases {
      try subscribe(vector)
      let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))

      XCTAssertEqual(delivered.sid, vector.sid, vector.name)
      XCTAssertEqual(delivered.scope, vector.scope, vector.name)
      XCTAssertEqual(delivered.payload.json, String(decoding: try b64u(vector.plaintext), as: UTF8.self))
      XCTAssertNil(delivered.replacesLocalNotificationId, vector.name)
      XCTAssertNotNil(ledger.entries()[vector.app_dedup_key], vector.name)
    }
  }

  func testUnknownSubscriptionsAreRejected() throws {
    let vector = try TestVectors.cp1Case("owui_reply")

    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(vector)), .reject(.unknownSubscription, scope: nil))
    XCTAssertTrue(PushRejection.unknownSubscription.mayDrop)
    XCTAssertTrue(ledger.entries().isEmpty)
  }

  func testUnreadableKeychainIsNeverDropped() throws {
    final class LockedStorage: PushSecretStorage {
      func read(account: String) throws -> Data? { throw PushKeyStoreError.keychain(-25308) }
      func write(_ data: Data, account: String) throws {}
      func delete(account: String) throws {}
      func accounts() throws -> [String] { [] }
    }
    let locked = PushReceiver(
      keys: PushKeyStore(storage: LockedStorage()), configStore: configStore, ledger: ledger)

    let outcome = locked.receive(userInfo: userInfo(try TestVectors.cp1Case("owui_reply")))

    XCTAssertEqual(outcome, .reject(.storageUnavailable, scope: nil))
    XCTAssertFalse(PushRejection.storageUnavailable.mayDrop)
  }

  func testForgedOrCorruptBodiesAreRejected() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    let record = try subscribe(vector)
    let other = try TestVectors.cp1Case("owui_reply_failed")

    // Encrypted to another key.
    var forged = userInfo(other)
    forged["cp"] = ["v": 1, "s": record.sid, "d": other.body]
    XCTAssertEqual(receiver.receive(userInfo: forged), .reject(.undecryptable, scope: record.scope))

    XCTAssertEqual(receiver.receive(userInfo: ["aps": [:]]), .reject(.malformedEnvelope, scope: nil))
    XCTAssertEqual(
      receiver.receive(userInfo: ["cp": ["v": 1, "s": record.sid, "d": "not base64!"]]),
      .reject(.malformedEnvelope, scope: nil))
    XCTAssertEqual(
      receiver.receive(userInfo: ["cp": ["v": 2, "s": record.sid, "d": vector.body]]),
      .reject(.unsupportedEnvelope, scope: nil))
    XCTAssertTrue(ledger.entries().isEmpty)
  }

  func testOnlyWhatTheFilteringRequestNamesMayBeDropped() {
    // Undecryptable (nothing to authenticate, no key, or failed
    // authentication) and switched off. Duplicates are their own outcome.
    for reason in [PushRejection.malformedEnvelope, .unknownSubscription, .undecryptable, .switchedOff] {
      XCTAssertTrue(reason.mayDrop, "\(reason)")
    }
    // Possibly genuine, authenticated, or unknown.
    for reason in [PushRejection.unsupportedEnvelope, .invalidPayload, .storageUnavailable] {
      XCTAssertFalse(reason.mayDrop, "\(reason)")
    }
  }

  func testAnAuthenticPushThatIsNotCP1IsRejectedButNotDroppable() throws {
    let record = try keys.create(scope: "owui:acct-1")
    for plaintext in [#"{"v":2,"k":"reply","dk":"d"}"#, #"{"v":1,"k":"poke","dk":"d"}"#, "[]"] {
      let body = try TestWebPush.encrypt(Data(plaintext.utf8), to: record)
      let outcome = receiver.receive(
        userInfo: ["cp": ["v": 1, "s": record.sid, "d": body.base64URLEncodedString()]])

      XCTAssertEqual(outcome, .reject(.invalidPayload, scope: "owui:acct-1"), plaintext)
    }
    XCTAssertFalse(PushRejection.invalidPayload.mayDrop)
    XCTAssertTrue(ledger.entries().isEmpty)
  }

  func testSwitchedOffKindsAndAccountsAreRejected() throws {
    let reply = try TestVectors.cp1Case("owui_reply")
    let channel = try TestVectors.cp1Case("owui_channel_unicode")
    try subscribe(reply)
    try subscribe(channel)
    var config = PushConfig.default
    config.enabledKinds = ["channel", "test"]
    config.disabledScopes = [channel.scope]
    try configStore.save(config)

    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(reply)), .reject(.switchedOff, scope: reply.scope))
    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(channel)), .reject(.switchedOff, scope: channel.scope))

    config = .default
    config.enabled = false
    try configStore.save(config)
    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(reply)), .reject(.switchedOff, scope: reply.scope))
    // A switched-off push does not use up its dedup key.
    XCTAssertTrue(ledger.entries().isEmpty)

    // A kind its own scope has off, while another scope keeps it on.
    config = .default
    config.scopeDisabledKinds = [reply.scope: ["reply"], "hermes:other": ["channel"]]
    try configStore.save(config)
    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(reply)), .reject(.switchedOff, scope: reply.scope))
    XCTAssertNotEqual(
      receiver.receive(userInfo: userInfo(channel)), .reject(.switchedOff, scope: channel.scope))
  }

  func testASwitchedOffReplyStillEndsItsWait() throws {
    let hermes = try TestVectors.cp1Case("hermes_reply")
    try subscribe(hermes)
    var config = PushConfig.default
    config.enabledKinds = ["waiting", "test"]
    try configStore.save(config)
    guard case .reject(.switchedOff, let scope, let ending?) = receiver.receive(userInfo: userInfo(hermes))
    else { return XCTFail("switched off, with the wait it ends") }
    XCTAssertEqual(scope, hermes.scope)
    XCTAssertTrue(ending.endsWaiting)
  }

  func testARepeatComesBackWithItsContentButSilent() throws {
    let vector = try TestVectors.cp1Case("hermes_reply")
    try subscribe(vector)

    let first = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let again = try repeated(receiver.receive(userInfo: userInfo(vector)))

    // It replaces the first on screen, so it shows the same thing, quietly.
    XCTAssertTrue(first.presentation.playsSound)
    XCTAssertFalse(again.presentation.playsSound)
    XCTAssertEqual(again.presentation.title, first.presentation.title)
    XCTAssertEqual(again.presentation.body, first.presentation.body)
    XCTAssertEqual(again.payload, first.payload)
    XCTAssertEqual(again.scope, vector.scope)
    XCTAssertNil(again.replacesLocalNotificationId)
  }

  func testAPushReplacesTheAppsOwnNotificationSilently() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    XCTAssertTrue(try ledger.claim(vector.app_dedup_key, localNotificationId: "1234"))

    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))

    XCTAssertEqual(delivered.replacesLocalNotificationId, "1234")
    // The app's copy already alerted: no sound and no banner, foreground or
    // not (the app is not even asked about a passive push).
    XCTAssertFalse(delivered.presentation.playsSound)
    XCTAssertTrue(delivered.presentation.quiet)
    XCTAssertNil(try repeated(receiver.receive(userInfo: userInfo(vector))).replacesLocalNotificationId)
    // The app's second claim learns its copy lost.
    XCTAssertEqual(
      try ledger.claimForApp(vector.app_dedup_key, localNotificationId: "1234"),
      .supersededByPush("1234"))
  }

  func testACalendarPushAfterItsReminderIsPassiveAndBeforeItAlerts() throws {
    let vector = try TestVectors.cp1Case("owui_calendar")
    try subscribe(vector)
    let key = vector.app_dedup_key
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: Date().addingTimeInterval(-60)))
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: Date().addingTimeInterval(-60)))

    let afterReminder = try delivery(receiver.receive(userInfo: userInfo(vector)))
    XCTAssertEqual(afterReminder.replacesLocalNotificationId, "1234")
    XCTAssertTrue(afterReminder.presentation.quiet)
    XCTAssertFalse(afterReminder.presentation.playsSound)

    // A reminder still pending: the push alerts, and the reminder goes.
    let other = PushLedger(directory: try temporaryDirectory())
    let early = PushReceiver(keys: keys, configStore: configStore, ledger: other)
    XCTAssertTrue(try other.claimReminder(key, localNotificationId: "1234", alertsAt: Date().addingTimeInterval(600)))

    let beforeReminder = try delivery(early.receive(userInfo: userInfo(vector)))
    XCTAssertEqual(beforeReminder.replacesLocalNotificationId, "1234")
    XCTAssertFalse(beforeReminder.presentation.quiet)
    XCTAssertTrue(beforeReminder.presentation.playsSound)
    // In the foreground too it alerts as the reminder would, not as the app
    // chooses: it is not handed to the app, whose in-app banner may be off.
    XCTAssertFalse(afterReminder.takesOverReminder)
    XCTAssertTrue(beforeReminder.takesOverReminder)
    let shown = PushNotificationUserInfo.decrypted(
      userInfo(vector), delivery: beforeReminder, tapKey: nil, repeated: false)
    XCTAssertEqual(shown[PushUserInfoKey.alertsNatively] as? Bool, true)
    let listed = PushNotificationUserInfo.decrypted(
      userInfo(vector), delivery: afterReminder, tapKey: nil, repeated: false)
    XCTAssertNil(listed[PushUserInfoKey.alertsNatively])

    // The take-over is the ledger's only as the push is handed to iOS.
    XCTAssertEqual(other.entries()[key]?.pushDelivered, false)
  }

  func testACalendarPushWithNoReminderAlertsNativelyInTheForeground() throws {
    let vector = try TestVectors.cp1Case("owui_calendar")
    try subscribe(vector)
    // No reminder for that start: this push is its only alert, so the app,
    // whose in-app banner may be off, does not decide it.
    let only = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let shown = PushNotificationUserInfo.decrypted(
      userInfo(vector), delivery: only, tapKey: nil, repeated: false)
    XCTAssertEqual(shown[PushUserInfoKey.alertsNatively] as? Bool, true)

    let reply = try TestVectors.cp1Case("owui_reply")
    try subscribe(reply)
    let routed = PushNotificationUserInfo.decrypted(
      userInfo(reply), delivery: try delivery(receiver.receive(userInfo: userInfo(reply))),
      tapKey: nil, repeated: false)
    XCTAssertNil(routed[PushUserInfoKey.alertsNatively])
  }

  /// A calendar push for a start whose reminder "1234" is still pending.
  private func takingOver() throws -> (push: PushDelivery, key: String) {
    let vector = try TestVectors.cp1Case("owui_calendar")
    try subscribe(vector)
    let key = vector.app_dedup_key
    XCTAssertTrue(
      try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: Date().addingTimeInterval(600)))
    return (try delivery(receiver.receive(userInfo: userInfo(vector))), key)
  }

  func testAPushTakesAReminderOverInOneStepEndingWithTheHandOver() throws {
    let (push, key) = try takingOver()
    var did: [String] = []
    let taken = { self.ledger.entries()[key]?.pushDelivered == true ? "recorded" : "not recorded" }
    XCTAssertEqual(
      receiver.publication(
        push, removeLocal: { did.append("remove \($0), \(taken())") }, take: { { did.append("show") } }),
      .handedOver)
    XCTAssertEqual(did, ["remove 1234, recorded", "show"])
    // The app's next sync leaves that start to the push.
    XCTAssertFalse(
      try ledger.claimReminder(key, localNotificationId: "5", alertsAt: Date().addingTimeInterval(600)))
  }

  /// The app was stopped before the system had its reminder. Opened again while
  /// the push is prepared, it sets one under a new id.
  func testAPushTakesOverTheReminderSetAnewWhileItWasPrepared() throws {
    let (push, key) = try takingOver()
    let later = Date().addingTimeInterval(600)
    for _ in 0..<2 {
      XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "9", alertsAt: later))
    }
    var did: [String] = []
    XCTAssertEqual(
      receiver.publication(push, removeLocal: { did.append($0) }, take: { { did.append("show") } }), .handedOver)
    XCTAssertEqual(did, ["1234", "9", "show"])
    XCTAssertFalse(try ledger.claimReminder(key, localNotificationId: "9", alertsAt: later))
    XCTAssertEqual(try ledger.claimForPush(key), .duplicate)
  }

  func testAPushOnlyListedInPlaceOfAnAlertedReminderRemovesItsCopy() throws {
    let vector = try TestVectors.cp1Case("owui_calendar")
    try subscribe(vector)
    XCTAssertTrue(
      try ledger.claimReminder(
        vector.app_dedup_key, localNotificationId: "77", alertsAt: Date().addingTimeInterval(-60)))
    // The system has it.
    XCTAssertTrue(
      try ledger.claimReminder(
        vector.app_dedup_key, localNotificationId: "77", alertsAt: Date().addingTimeInterval(-60)))
    let push = try delivery(receiver.receive(userInfo: userInfo(vector)))
    var did: [String] = []
    XCTAssertEqual(
      receiver.publication(push, removeLocal: { did.append($0) }, take: { { did.append("show") } }), .handedOver)
    XCTAssertEqual(did, ["77", "show"])
  }

  // Refused after it was read, for whatever reason: the reminder is neither
  // removed nor recorded as taken over, so it alerts, and a sync keeps it.
  func testAPushThatIsNotShownLeavesTheReminderToAlert() throws {
    let sid = try TestVectors.cp1Case("owui_calendar").sid
    let refusals: [(PushPublication, () throws -> Void)] = [
      (.subscriptionRemoved, { try self.ledger.removeSubscription(sid: sid, from: self.keys) }),
      (.unconfirmed, { self.storage.failsReads = true }),
    ]
    for (expected, refuse) in refusals {
      try setUpWithError()
      let (push, key) = try takingOver()
      let before = ledger.entries()
      try refuse()
      var did: [String] = []
      XCTAssertEqual(
        receiver.publication(push, removeLocal: { did.append($0) }, take: { { did.append("show") } }), expected)

      let expiry = PushExpiryContent("generic")
      expiry.set("decrypted", from: push, withdrawn: "nothing")
      expiry.handOver(through: receiver, removeLocal: { did.append($0) }, take: { { did.append($0) } })
      XCTAssertEqual(did, ["nothing"])
      XCTAssertEqual(ledger.entries(), before)
      XCTAssertTrue(
        try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: Date().addingTimeInterval(600)))
    }
  }

  // Time ran out while the push waited for the lock, and iOS got the
  // withdrawn content: the push, getting the lock after all, shows nothing
  // and so takes nothing.
  func testAPushIOSAlreadyHasContentForLeavesTheReminderToAlert() throws {
    let (push, key) = try takingOver()
    let before = ledger.entries()
    var did: [String] = []
    XCTAssertEqual(
      receiver.publication(push, removeLocal: { did.append($0) }, take: { nil }), .alreadyHandedOver)
    XCTAssertEqual(did, [])
    XCTAssertEqual(ledger.entries(), before)
    XCTAssertEqual(ledger.entries()[key]?.localNotificationId, "1234")
  }

  func testAPushHandedOverAsTimeRunsOutTakesTheReminderOverToo() throws {
    let (push, key) = try takingOver()
    let expiry = PushExpiryContent("generic")
    expiry.set("decrypted", from: push, withdrawn: "nothing")
    var did: [String] = []
    expiry.handOver(through: receiver, removeLocal: { did.append($0) }, take: { { did.append($0) } })
    XCTAssertEqual(did, ["1234", "decrypted"])
    XCTAssertEqual(ledger.entries()[key]?.pushDelivered, true)
  }

  func testACalendarPushInTheLastSecondsBeforeItsReminderLeavesItTheAlert() throws {
    let vector = try TestVectors.cp1Case("owui_calendar")
    try subscribe(vector)
    let key = vector.app_dedup_key
    // On the ledger's own clock, so no stall can move it past the lead.
    let now = Date()
    let ledger = PushLedger(directory: try temporaryDirectory(), now: { now })
    let receiver = PushReceiver(keys: keys, configStore: configStore, ledger: ledger)
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: now.addingTimeInterval(2)))
    XCTAssertTrue(try ledger.claimReminder(key, localNotificationId: "1234", alertsAt: now.addingTimeInterval(2)))

    let shown = try delivery(receiver.receive(userInfo: userInfo(vector)))
    XCTAssertTrue(receiver.publish(shown) {})
    // Listed quietly; the pending reminder stays, and so does its claim.
    XCTAssertNil(shown.replacesLocalNotificationId)
    XCTAssertTrue(shown.presentation.quiet)
    XCTAssertFalse(shown.presentation.playsSound)
    XCTAssertFalse(shown.takesOverReminder)
    XCTAssertEqual(ledger.entries()[key]?.pushDelivered, false)
  }

  func testOnlyACalendarPushWithACalendarKeyMayTouchACalendarClaim() throws {
    let record = try keys.create(scope: "owui:acct-1")
    let calendarKey = "owui:acct-1|calendar:e1:100"
    let chatKey = "owui:acct-1|chat:c1:m1"
    let later = Date().addingTimeInterval(600)
    XCTAssertTrue(try ledger.claimReminder(calendarKey, localNotificationId: "7", alertsAt: later))
    XCTAssertTrue(try ledger.claim(chatKey, localNotificationId: "8"))
    let before = ledger.entries()

    for plaintext in [
      #"{"v":1,"k":"reply","dk":"calendar:e1:100","t":"Not a calendar alert"}"#,
      #"{"v":1,"k":"calendar","dk":"chat:c1:m1","t":"Standup"}"#,
    ] {
      let body = try TestWebPush.encrypt(Data(plaintext.utf8), to: record)
      let outcome = receiver.receive(
        userInfo: ["cp": ["v": 1, "s": record.sid, "d": body.base64URLEncodedString()]])
      XCTAssertEqual(outcome, .reject(.invalidPayload, scope: "owui:acct-1"), plaintext)
    }
    XCTAssertEqual(ledger.entries(), before)
  }

  func testAPushIsNotPublishedOnceItsSubscriptionIsGone() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    XCTAssertTrue(receiver.isStillSubscribed(delivered))

    // Signed out in the app while the extension held the content.
    try keys.delete(sid: vector.sid)
    XCTAssertFalse(receiver.isStillSubscribed(delivered))
  }

  func testContentLeftForATimeoutIsWithdrawnOnceItsSubscriptionIsGone() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let expiry = PushExpiryContent("generic")
    var handed: [String] = []
    expiry.handOver(through: receiver) { handed.append($0) }
    expiry.set("decrypted", from: delivered, withdrawn: "nothing")
    expiry.handOver(through: receiver) { handed.append($0) }

    // Signed out in the app before the extension's time ran out.
    try ledger.removeSubscription(sid: vector.sid, from: keys)
    expiry.handOver(through: receiver) { handed.append($0) }
    XCTAssertEqual(handed, ["generic", "decrypted", "nothing"])
  }

  // The app marks a subscription removed under the ledger's lock before it
  // deletes its key and clears the account's notifications; the extension
  // hands content to iOS only under that lock, after checking both.
  func testAPushIsNotPublishedWhileItsRemovalIsMarked() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    // The key could not be deleted: the mark still holds.
    storage.failsDeletes = true
    XCTAssertThrowsError(try ledger.removeSubscription(sid: vector.sid, from: keys))
    XCTAssertNotNil(try keys.record(sid: vector.sid))

    var handed = false
    XCTAssertFalse(receiver.publish(delivered) { handed = true })
    XCTAssertFalse(handed)
  }

  func testAnotherSubscriptionsRemovalLeavesAPushShown() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let other = try keys.create(scope: "owui:acct-other")
    try ledger.removeSubscription(sid: other.sid, from: keys)

    var handed = false
    XCTAssertTrue(receiver.publish(delivered) { handed = true })
    XCTAssertTrue(handed)
  }

  func testASignInAfterASignOutShowsTheAccountsPushesAgain() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let old = try delivery(receiver.receive(userInfo: userInfo(vector)))
    try ledger.removeSubscription(sid: vector.sid, from: keys)
    XCTAssertFalse(receiver.publish(old) {})

    // Signed in again: a new subscription for the same account.
    let fresh = try keys.create(scope: vector.scope)
    var handed = false
    XCTAssertTrue(receiver.publish(try push(to: fresh)) { handed = true })
    XCTAssertTrue(handed)
    XCTAssertFalse(receiver.publish(old) {})
  }

  // A subscription replaced by a newer one of the same account (a new
  // endpoint, a setup again) is removed after the new one is made, and a
  // newer spare is removed while an older one stays in use: only the one
  // removed stops showing.
  func testRemovingOneSubscriptionOfAnAccountLeavesItsOthersShown() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let older = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let newer = try keys.create(scope: vector.scope)
    let newerPush = try push(to: newer)

    try ledger.removeSubscription(sid: newer.sid, from: keys)
    XCTAssertTrue(receiver.publish(older) {})
    XCTAssertFalse(receiver.publish(newerPush) {})

    // The replacement's clock reads earlier than the one it replaces (a
    // clock set back, or the same millisecond): only its id counts.
    let replacement = try keys.create(scope: vector.scope, now: Date(timeIntervalSince1970: -1))
    try ledger.removeSubscription(sid: vector.sid, from: keys)
    XCTAssertTrue(receiver.publish(try push(to: replacement)) {})
    XCTAssertFalse(receiver.publish(older) {})
  }

  // A key whose deletion failed stays marked; the app's list of
  // subscriptions leaves it out, so setup makes a new one instead of
  // reusing it, and tries the deletion again.
  func testASubscriptionWhoseDeletionFailedIsNotOfferedAgain() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    storage.failsDeletes = true
    XCTAssertThrowsError(try ledger.removeSubscription(sid: vector.sid, from: keys))
    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [])

    storage.failsDeletes = false
    let fresh = try keys.create(scope: vector.scope)
    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [fresh.sid])
    XCTAssertNil(try keys.record(sid: vector.sid))
  }

  // A removal list that can't be read may hold any subscription now on the
  // device: none of them is offered to setup, and the app deletes them and
  // writes the list again, keeping a mark for each key it could not delete.
  // Setup then makes new subscriptions, whose pushes show.
  func testAnUnreadableRemovalListIsRepairedWithoutOfferingWhatItMayMark() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let old = try delivery(receiver.receive(userInfo: userInfo(vector)))
    try corruptRemovals()

    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [])
    XCTAssertNil(try keys.record(sid: vector.sid))
    let fresh = try keys.create(scope: vector.scope)
    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [fresh.sid])
    XCTAssertTrue(receiver.publish(try push(to: fresh)) {})
    XCTAssertFalse(receiver.publish(old) {})
  }

  func testAnUnreadableRemovalListKeepsAMarkForAKeyThatCouldNotBeDeleted() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let marked = try delivery(receiver.receive(userInfo: userInfo(vector)))
    storage.failsDeletes = true
    XCTAssertThrowsError(try ledger.removeSubscription(sid: vector.sid, from: keys))
    let other = try keys.create(scope: "owui:acct-other")

    // Corrupted, then another removal writes the list: it must not forget
    // the mark of a key still there.
    try corruptRemovals()
    XCTAssertThrowsError(try ledger.removeSubscription(sid: other.sid, from: keys))
    XCTAssertNotNil(try keys.record(sid: vector.sid))
    XCTAssertFalse(receiver.publish(marked) {})
    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [])

    // Once the keys can go, they do, and the list forgets them.
    storage.failsDeletes = false
    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [])
    XCTAssertNil(try keys.record(sid: vector.sid))
    XCTAssertNil(try keys.record(sid: other.sid))
  }

  // Without the lock the marks can't be trusted: none is offered.
  func testNoSubscriptionIsOfferedWithoutTheLedgersLock() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let directory = try temporaryDirectory()
    try FileManager.default.removeItem(at: directory)
    try Data().write(to: directory)
    let ledger = PushLedger(directory: directory)

    XCTAssertEqual(try ledger.liveSubscriptions(from: keys).map(\.sid), [])
    XCTAssertNotNil(try keys.record(sid: vector.sid))
  }

  // A push not handed over because its subscription couldn't be confirmed
  // keeps nothing it claimed for itself: once storage reads again, the same
  // push alerts, and a claim another delivery holds stays.
  func testAPushThatCouldNotBeConfirmedGivesBackItsOwnClaim() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let first = try delivery(receiver.receive(userInfo: userInfo(vector)))
    storage.failsReads = true
    XCTAssertEqual(receiver.publication(first) {}, .unconfirmed)
    storage.failsReads = false

    let again = try delivery(receiver.receive(userInfo: userInfo(vector)))
    XCTAssertEqual(receiver.publication(again) {}, .handedOver)
    let repeated = try repeated(receiver.receive(userInfo: userInfo(vector)))
    storage.failsReads = true
    XCTAssertEqual(receiver.publication(repeated) {}, .unconfirmed)
    storage.failsReads = false
    XCTAssertNoThrow(try self.repeated(receiver.receive(userInfo: userInfo(vector))))
  }

  private func corruptRemovals() throws {
    try Data("not json".utf8).write(to: directory.appendingPathComponent("removed-subscriptions.json"))
  }

  // iOS ends the extension soon after its time runs out: content waits only
  // briefly for the lock, and goes withdrawn without it.
  func testATimeoutHandsOverTheWithdrawnContentWhenTheLockIsBusy() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let expiry = PushExpiryContent("generic")
    expiry.set("decrypted", from: delivered, withdrawn: "nothing")

    let lockPath = directory.appendingPathComponent("ledger.json.lock").path
    let holder = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    XCTAssertGreaterThanOrEqual(holder, 0)
    defer { close(holder) }
    XCTAssertEqual(flock(holder, LOCK_EX), 0)

    var handed: [String] = []
    expiry.handOver(through: receiver, waitingAtMost: 0.05) { handed.append($0) }
    XCTAssertEqual(handed, ["nothing"])

    flock(holder, LOCK_UN)
    expiry.handOver(through: receiver, waitingAtMost: 0.05) { handed.append($0) }
    XCTAssertEqual(handed, ["nothing", "decrypted"])
  }

  // Whatever can't be read between the decryption and the hand-over, the
  // decrypted content is not shown: the subscription can't be confirmed.
  func testDecryptedContentIsNotHandedOverWhenItsSubscriptionCannotBeConfirmed() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    let unconfirmable: [(String, (PushLedger, URL) throws -> Void)] = [
      ("the Keychain can't be read", { _, _ in self.storage.failsReads = true }),
      ("the removal marks can't be read", { _, directory in
        try Data("not json".utf8).write(
          to: directory.appendingPathComponent("removed-subscriptions.json"))
      }),
      ("the ledger's lock can't be taken", { _, directory in
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
      }),
    ]
    for (name, breakIt) in unconfirmable {
      storage.failsReads = false
      let directory = try temporaryDirectory()
      let ledger = PushLedger(directory: directory)
      let receiver = PushReceiver(keys: keys, configStore: configStore, ledger: ledger)
      try subscribe(vector)
      let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
      try breakIt(ledger, directory)

      var handed = false
      XCTAssertFalse(receiver.publish(delivered) { handed = true }, name)
      XCTAssertFalse(handed, name)
      let expiry = PushExpiryContent("generic")
      expiry.set("decrypted", from: delivered, withdrawn: "nothing")
      var expired: [String] = []
      expiry.handOver(through: receiver) { expired.append($0) }
      XCTAssertEqual(expired, ["nothing"], name)
    }
    storage.failsReads = false

    // The timeout with no receiver to confirm it.
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    let expiry = PushExpiryContent("generic")
    expiry.set("decrypted", from: delivered, withdrawn: "nothing")
    var expired: [String] = []
    expiry.handOver(through: nil) { expired.append($0) }
    XCTAssertEqual(expired, ["nothing"])
  }

  /// A reply push to `record`, decrypted.
  private func push(to record: PushKeyRecord) throws -> PushDelivery {
    let plaintext = #"{"v":1,"k":"reply","dk":"chat:c9:\#(record.sid)","t":"Back again"}"#
    let body = try TestWebPush.encrypt(Data(plaintext.utf8), to: record)
    return try delivery(
      receiver.receive(
        userInfo: ["cp": ["v": 1, "s": record.sid, "d": body.base64URLEncodedString()]]))
  }

  func testAClaimWithoutALocalNotificationIsADuplicate() throws {
    let vector = try TestVectors.cp1Case("owui_reply")
    try subscribe(vector)
    XCTAssertTrue(try ledger.claim(vector.app_dedup_key, localNotificationId: nil))

    XCTAssertFalse(try repeated(receiver.receive(userInfo: userInfo(vector))).presentation.playsSound)
  }

  func testATestPushRecordsItsNonceEvenWhenSwitchedOff() throws {
    let vector = try TestVectors.cp1Case("test")
    try subscribe(vector)
    var config = PushConfig.default
    config.enabled = false
    try configStore.save(config)

    XCTAssertEqual(
      receiver.receive(userInfo: userInfo(vector)), .reject(.switchedOff, scope: vector.scope))
    XCTAssertEqual(try configStore.takeVerifiedNonces(sid: vector.sid), ["Nn3wq0Xk"])
    XCTAssertEqual(try configStore.takeVerifiedNonces(sid: vector.sid), [])

    try configStore.save(.default)
    let delivered = try delivery(receiver.receive(userInfo: userInfo(vector)))
    XCTAssertEqual(delivered.presentation.title, "Push notifications work")
    XCTAssertEqual(try configStore.takeVerifiedNonces(sid: vector.sid), ["Nn3wq0Xk"])
  }

  func testTheConfigMirrorRoundTripsAndToleratesMissingFields() throws {
    let config = PushConfig(
      enabled: false, sound: false, enabledKinds: ["reply"], disabledScopes: ["owui:x"],
      scopeDisabledKinds: ["owui:a": ["cron"]],
      scopeLabels: ["owui:a": "Home"], showScopeLabel: true, strings: ["testTitle": "T"])
    try configStore.save(config)
    XCTAssertEqual(PushConfigStore(directory: directory).load(), config)

    try Data(#"{"sound":false}"#.utf8).write(to: directory.appendingPathComponent("config.json"))
    var expected = PushConfig.default
    expected.sound = false
    XCTAssertEqual(configStore.load(), expected)

    try FileManager.default.removeItem(at: directory.appendingPathComponent("config.json"))
    XCTAssertEqual(configStore.load(), .default)
  }

  func testVerifiedNoncesAreKeptPerSidAndBounded() throws {
    for index in 0..<20 {
      try configStore.recordVerifiedNonce("n\(index)", sid: "a")
    }
    try configStore.recordVerifiedNonce("n19", sid: "a")
    try configStore.recordVerifiedNonce("x", sid: "b")

    XCTAssertEqual(try configStore.takeVerifiedNonces(sid: "a"), (4..<20).map { "n\($0)" })
    XCTAssertEqual(try configStore.takeVerifiedNonces(sid: "b"), ["x"])
  }
}
