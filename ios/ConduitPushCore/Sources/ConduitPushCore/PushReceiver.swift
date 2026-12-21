import Foundation

/// Why a push is not shown with content.
public enum PushRejection: Equatable {
  /// No `cp` envelope, or one without a readable sid and body.
  case malformedEnvelope
  /// A `cp` envelope of a version this build does not understand.
  case unsupportedEnvelope
  /// No subscription has this sid.
  case unknownSubscription
  /// The subscription could not be read, for example before the first
  /// unlock. Nothing is known about the push, so it is never dropped.
  case storageUnavailable
  /// Authenticated decryption or the body checks failed.
  case undecryptable
  /// It decrypted, but is not a `cp/1` payload.
  case invalidPayload
  /// The user switched push, this kind, or this account off on this device.
  case switchedOff

  /// Whether the extension may drop the push once Apple grants the
  /// notification filtering entitlement. The entitlement request commits to
  /// dropping only pushes that fail authenticated decryption, duplicates
  /// (`PushReceiveOutcome.duplicate`), and kinds or accounts the user turned
  /// off on the device.
  ///
  /// - A malformed envelope carries nothing that could pass authenticated
  ///   decryption (no envelope, no sid, or a body that is not base64url), so
  ///   it counts as undecryptable and may go, as may an unknown sid, whose
  ///   push no key on this device can authenticate.
  /// - An unsupported envelope version is not known to be undecryptable: it
  ///   may be a genuine push from a newer relay, so it stays.
  /// - An invalid payload passed authenticated decryption, so it is not
  ///   undecryptable either and stays, as does unreadable storage.
  public var mayDrop: Bool {
    switch self {
    case .malformedEnvelope, .unknownSubscription, .undecryptable, .switchedOff:
      return true
    case .unsupportedEnvelope, .storageUnavailable, .invalidPayload:
      return false
    }
  }
}

/// A push that decrypted and should be shown.
public struct PushDelivery: Equatable {
  public let sid: String
  public let scope: String
  public let payload: PushPayload
  public let presentation: PushPresentation
  /// The app's own notification for the same item, to remove first.
  public let replacesLocalNotificationId: String?
  /// It alerts in place of the app's reminder, still pending, that it takes
  /// back: shown as the reminder would be, never left to the app to decide.
  public var takesOverReminder: Bool = false
  /// When this push claimed its dedup key afresh, so a push not shown gives
  /// that claim back ([PushReceiver.publication]).
  public var claimedAt: Double?
}

/// How a delivery's publication went.
public enum PushPublication: Equatable {
  case handedOver
  /// Its subscription is gone or marked removed: the account was signed out.
  case subscriptionRemoved
  /// Its subscription could not be confirmed (the Keychain, the ledger's
  /// lock or its removal list could not be read).
  case unconfirmed
}

/// What the extension does with a delivery, in order, ending with handing it
/// to iOS. iOS may end the extension as soon as it has the content, so
/// nothing a delivery undoes or records may come after that.
public enum PushPublishStep: Equatable {
  /// Remove the app's notification under this id, pending or delivered.
  case removeLocal(String)
  /// Record the take-over of the app's pending reminder.
  case recordTakeOver
  /// Hand the content to iOS.
  case publish
}

extension PushDelivery {
  public var publishSteps: [PushPublishStep] {
    var steps: [PushPublishStep] = []
    if let localId = replacesLocalNotificationId { steps.append(.removeLocal(localId)) }
    if takesOverReminder { steps.append(.recordTakeOver) }
    steps.append(.publish)
    return steps
  }
}

public enum PushReceiveOutcome: Equatable {
  /// Show it.
  case deliver(PushDelivery)
  /// Already shown, by an earlier push or by the app. The relay collapses
  /// repeats of a message (`apns-collapse-id` is its `Topic`), so this
  /// notification replaces the one on screen: the delivery is what to show
  /// again, quietly, unless the extension may drop it.
  case duplicate(PushDelivery)
  /// Not shown with content. `scope` is the subscription's, when the sid is
  /// known, so even the generic notification can be cleared with its account.
  case reject(PushRejection, scope: String?)
}

/// Decides what a push shows, from the stores alone: no network, only the
/// Keychain, App Group files and CryptoKit (docs/push/PROTOCOL.md section 7).
public final class PushReceiver {
  private let keys: PushKeyStore
  private let configStore: PushConfigStore
  private let ledger: PushLedger

  public init(keys: PushKeyStore, configStore: PushConfigStore, ledger: PushLedger) {
    self.keys = keys
    self.configStore = configStore
    self.ledger = ledger
  }

  public func receive(userInfo: [AnyHashable: Any]) -> PushReceiveOutcome {
    guard let envelope = PushEnvelope(userInfo: userInfo) else {
      let reason: PushRejection =
        PushEnvelope.hasOtherVersion(userInfo) ? .unsupportedEnvelope : .malformedEnvelope
      return .reject(reason, scope: nil)
    }

    let found: PushKeyRecord?
    do {
      found = try keys.record(sid: envelope.sid)
    } catch {
      return .reject(.storageUnavailable, scope: nil)
    }
    guard let record = found else { return .reject(.unknownSubscription, scope: nil) }

    let payload: PushPayload
    do {
      let plaintext = try WebPushDecryptor.decrypt(
        envelope.body,
        privateKey: record.agreementKey(),
        authSecret: record.authSecret
      )
      do {
        payload = try PushPayload.parse(plaintext)
      } catch {
        return .reject(.invalidPayload, scope: record.scope)
      }
    } catch {
      return .reject(.undecryptable, scope: record.scope)
    }

    // A test proves the path works even when its notification is not shown.
    if payload.kind == .test, let nonce = payload.nonce {
      try? configStore.recordVerifiedNonce(nonce, sid: record.sid)
    }

    // Only a calendar alert may reach a calendar claim, and only through
    // one: a push of another kind could otherwise take the app's reminder.
    guard (payload.kind == .calendar) == payload.dedupKey.hasPrefix("calendar:") else {
      return .reject(.invalidPayload, scope: record.scope)
    }

    let config = configStore.load()
    guard config.allows(payload.kind, scope: record.scope) else {
      return .reject(.switchedOff, scope: record.scope)
    }

    var presentation = PushPresentation.make(
      payload: payload,
      scope: record.scope,
      config: config
    )
    // An unreadable ledger is not a duplicate: show the push.
    let stamped = try? ledger.claimForPushStamped(payload.appDedupKey(scope: record.scope))
    let claim = stamped?.claim ?? .claimed
    var replacedId: String?
    switch claim {
    case .claimed:
      break
    case .duplicate:
      // The first copy already alerted the user.
      presentation.playsSound = false
    case .replacesLocal(let localId):
      // The local copy already alerted the user: list this one, no more.
      replacedId = localId
      presentation.playsSound = false
      presentation.quiet = true
    case .reminderAlertsSoon:
      // The app's reminder alerts within moments, and keeps the start: this
      // is only listed, and takes nothing back.
      presentation.playsSound = false
      presentation.quiet = true
    case .takesOverPending(let localId):
      // The app's reminder has not alerted: this alerts, and it goes.
      replacedId = localId
    }

    var delivery = PushDelivery(
      sid: record.sid,
      scope: record.scope,
      payload: payload,
      presentation: presentation,
      replacesLocalNotificationId: replacedId
    )
    if case .takesOverPending = claim { delivery.takesOverReminder = true }
    delivery.claimedAt = stamped?.claimedAt
    return claim == .duplicate ? .duplicate(delivery) : .deliver(delivery)
  }

  /// Whether the delivery's subscription is still on the device. Checked
  /// right before its content is handed to iOS: a sign-out in the app may
  /// have removed it since the push was read.
  public func isStillSubscribed(_ delivery: PushDelivery) -> Bool {
    do {
      return try keys.record(sid: delivery.sid) != nil
    } catch {
      // Unreadable is not removed: the Keychain was just read.
      return true
    }
  }

  /// Hands `delivery`'s content to iOS through `handOver`, only once its
  /// subscription is confirmed: its key is there and the app has not marked
  /// it removed. Checked and handed over under the ledger's lock, which the
  /// app's sign-out takes to mark the removal and delete the key before it
  /// clears the account's notifications: content handed over here is
  /// already with iOS when that clearing starts. Anything that can't be read
  /// (the Keychain, the lock, the marks) leaves it unconfirmed.
  /// With `waitingAtMost`, a lock not got by then leaves it unconfirmed.
  ///
  /// A push not handed over gives back the dedup claim it made afresh; one
  /// left unconfirmed also gives back its take-over of the app's reminder,
  /// which the extension puts back. A removed subscription's account was
  /// signed out, so its reminder stays gone.
  public func publication(
    _ delivery: PushDelivery, waitingAtMost wait: TimeInterval? = nil, _ handOver: () -> Void
  ) -> PushPublication {
    let result: PushPublication
    do {
      result = try ledger.whileRemovalsHeld(waitingAtMost: wait) { wasRemoved in
        guard try keys.record(sid: delivery.sid) != nil, !wasRemoved(delivery.sid) else {
          return .subscriptionRemoved
        }
        handOver()
        return .handedOver
      }
    } catch {
      result = .unconfirmed
    }
    guard result != .handedOver else { return result }
    let key = delivery.payload.appDedupKey(scope: delivery.scope)
    if let claimedAt = delivery.claimedAt {
      try? ledger.releasePushClaim(key, claimedAt: claimedAt, waitingAtMost: wait)
    }
    if result == .unconfirmed, delivery.takesOverReminder,
      let localId = delivery.replacesLocalNotificationId
    {
      try? ledger.undoTakeOver(key, localNotificationId: localId, waitingAtMost: wait)
    }
    return result
  }

  /// Whether [publication] handed `delivery` over.
  public func publish(
    _ delivery: PushDelivery, waitingAtMost wait: TimeInterval? = nil, _ handOver: () -> Void
  ) -> Bool {
    publication(delivery, waitingAtMost: wait, handOver) == .handedOver
  }

  /// Records `delivery`'s take-over of the app's pending reminder, once its
  /// content was handed to iOS: an extension stopped before that leaves the
  /// reminder owning its start.
  public func recordTakeOver(_ delivery: PushDelivery) {
    guard delivery.takesOverReminder, let localId = delivery.replacesLocalNotificationId else { return }
    try? ledger.takeOver(delivery.payload.appDedupKey(scope: delivery.scope), localNotificationId: localId)
  }

  /// The config for text shown without content.
  public func currentConfig() -> PushConfig {
    configStore.load()
  }
}

/// What the extension hands to iOS if its time runs out before it publishes.
/// Content decrypted from a push goes only while the push's subscription is
/// still on the device, as at the publish step: a sign-out in the app may
/// have removed it since the push was read.
public final class PushExpiryContent<Content> {
  private let lock = NSLock()
  private var content: Content
  private var decrypted: (delivery: PushDelivery, withdrawn: Content)?

  public init(_ content: Content) {
    self.content = content
  }

  /// Content that shows nothing decrypted.
  public func set(_ content: Content) {
    lock.lock()
    defer { lock.unlock() }
    self.content = content
    decrypted = nil
  }

  /// `content` decrypted from `delivery`, and what to show instead once its
  /// subscription is gone.
  public func set(_ content: Content, from delivery: PushDelivery, withdrawn: Content) {
    lock.lock()
    defer { lock.unlock() }
    self.content = content
    decrypted = (delivery, withdrawn)
  }

  /// Hands the content to `handOver` now. Decrypted content goes only
  /// through `receiver` ([PushReceiver.publish]); otherwise the withdrawn
  /// content does.
  /// The lock is waited for at most `wait`: iOS ends the extension soon
  /// after its time runs out. Answers how decrypted content went, or nil
  /// when there was none.
  @discardableResult
  public func handOver(
    through receiver: PushReceiver?, waitingAtMost wait: TimeInterval = 0.5,
    _ handOver: (Content) -> Void
  ) -> PushPublication? {
    lock.lock()
    let (content, decrypted) = (self.content, self.decrypted)
    lock.unlock()
    guard let decrypted else {
      handOver(content)
      return nil
    }
    let result =
      receiver?.publication(decrypted.delivery, waitingAtMost: wait, { handOver(content) })
      ?? .unconfirmed
    if result != .handedOver { handOver(decrypted.withdrawn) }
    return result
  }
}
