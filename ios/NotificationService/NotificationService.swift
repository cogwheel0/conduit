import UserNotifications
import os

// Shows Conduit's end-to-end-encrypted pushes (docs/push/PROTOCOL.md
// section 7). The relay sends an APNs alert with the localized "New
// notification" text, `mutable-content`, and the encrypted payload in `cp`;
// this extension decrypts it and replaces the alert.
//
// The ConduitPushCore sources are compiled into this target directly.
//
// What Conduit told Apple when it asked for the notification filtering
// entitlement (com.apple.developer.usernotifications.filtering), and what
// this extension must keep doing:
//   - It makes no network requests.
//   - It uses only the Keychain, App Group files and CryptoKit.
//   - It drops only pushes that fail authenticated decryption, duplicates
//     of a notification already shown, and pushes for a kind or account the
//     user turned off on this device.
// Until the entitlement is granted (ConduitPushFilteringEnabled is NO), those
// pushes are shown as passive, silent generic notifications instead, except
// duplicates: a repeat replaces the notification already on screen (the
// relay's apns-collapse-id), so it is shown again with its content, quietly.

final class NotificationService: UNNotificationServiceExtension {
  private static let log = Logger(
    subsystem: "app.cogwheel.conduit.NotificationService",
    category: "push"
  )

  private let lock = NSLock()
  private var contentHandler: ((UNNotificationContent) -> Void)?
  private var receiver: PushReceiver?
  private var bestAttempt: PushExpiryContent<UNNotificationContent>?

  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    let original = request.content
    let bestAttempt = PushExpiryContent(Self.passive(original, config: .default))
    lock.withLock {
      self.contentHandler = contentHandler
      self.bestAttempt = bestAttempt
    }

    guard let appGroup = PushSharedContainer.appGroupIdentifier(),
      let directory = PushSharedContainer.directory(appGroup: appGroup)
    else {
      Self.log.error("No App Group container; showing the generic notification")
      finish(with: Self.passive(original, config: .default))
      return
    }

    let receiver = PushReceiver(
      keys: PushKeyStore(accessGroup: appGroup),
      configStore: PushConfigStore(directory: directory),
      ledger: PushLedger(directory: directory)
    )
    lock.withLock { self.receiver = receiver }
    let config = receiver.currentConfig()
    bestAttempt.set(Self.passive(original, config: config))

    let filtering = PushSharedContainer.isFilteringEnabled()
    let withdrawn = filtering ? UNNotificationContent() : Self.passive(original, config: config)
    // Signed out in the app since the push was read: its content stays unshown.
    let signedOut = { (delivery: PushDelivery) -> Bool in
      guard !receiver.isStillSubscribed(delivery) else { return false }
      self.withdraw(withdrawn, filtering: filtering)
      return true
    }
    // Hands `content` over under the ledger's lock, unless the app signed
    // the account out (PushReceiver.publication).
    let publish = { (delivery: PushDelivery, content: UNNotificationContent) in
      let result = receiver.publication(
        delivery, removeLocal: Self.removeLocal,
        take: { self.takeHandler().map { handler in { handler(content) } } })
      if result == .subscriptionRemoved || result == .unconfirmed {
        self.withdraw(withdrawn, filtering: filtering)
      }
    }
    switch receiver.receive(userInfo: original.userInfo) {
    case .deliver(let delivery):
      if signedOut(delivery) { return }
      let shown = Self.decrypted(original, delivery: delivery, tapKey: Self.tapKey(appGroup))
      // From here the push alerts with its content also if time runs out
      // while it waits for the lock.
      bestAttempt.set(shown, from: delivery, withdrawn: withdrawn)
      Self.removeEndedWaiting(delivery.payload, scope: delivery.scope)
      publish(delivery, shown)
    case .duplicate(let delivery):
      if signedOut(delivery) { return }
      Self.log.notice("Push repeats one already shown, drop: \(filtering, privacy: .public)")
      Self.removeEndedWaiting(delivery.payload, scope: delivery.scope)
      if filtering {
        finish(with: UNNotificationContent())
      } else {
        publish(delivery, Self.repeated(original, delivery: delivery, tapKey: Self.tapKey(appGroup)))
      }
    case .reject(let reason, let scope, let ending):
      if let ending, let scope { Self.removeEndedWaiting(ending, scope: scope) }
      let drop = reason.mayDrop && filtering
      Self.log.notice(
        "Not showing push content: \(String(describing: reason), privacy: .public), drop: \(drop, privacy: .public)"
      )
      finish(with: drop ? UNNotificationContent() : Self.passive(original, config: config, scope: scope))
    }
  }

  override func serviceExtensionTimeWillExpire() {
    let (attempt, receiver) = lock.withLock { (bestAttempt, self.receiver) }
    attempt?.handOver(through: receiver, removeLocal: Self.removeLocal, take: takeHandler)
  }

  private func withdraw(_ withdrawn: UNNotificationContent, filtering: Bool) {
    Self.log.notice("Push's subscription is gone, drop: \(filtering, privacy: .public)")
    finish(with: withdrawn)
  }

  /// Removes the app's notification `localId`, pending or delivered: the
  /// app's copy a push replaces, or its reminder a push alerts in place of.
  /// Removal runs on another thread with no completion, so the pending list
  /// is read after it, and the request removed again if still listed. Nothing
  /// waits for that: the push is handed over meanwhile.
  private static func removeLocal(_ localId: String) {
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: [localId])
    center.removeDeliveredNotifications(withIdentifiers: [localId])
    center.getPendingNotificationRequests { requests in
      if requests.contains(where: { $0.identifier == localId }) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [localId])
      }
    }
  }

  /// Removes what says that the chat of `payload`, a push to `scope`, waits, once
  /// it no longer does: also where the push itself is not shown.
  /// Asked for before the push is handed over, as iOS may end the extension
  /// after that; a list that takes long is not waited for.
  private static func removeEndedWaiting(_ payload: PushPayload, scope: String) {
    // Nothing is listed for a push that ends no wait.
    guard payload.endsWaiting else { return }
    let center = UNUserNotificationCenter.current()
    let removed = DispatchSemaphore(value: 0)
    center.getDeliveredNotifications { notifications in
      let shown = notifications.map(\.request).map {
        (id: $0.identifier, thread: $0.content.threadIdentifier, userInfo: $0.content.userInfo)
      }
      let ended = payload.endedWaiting(among: shown, scope: scope)
      if !ended.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ended) }
      removed.signal()
    }
    _ = removed.wait(timeout: .now() + 2)
  }

  /// Hands `content` to the system once; later calls are ignored.
  private func finish(with content: UNNotificationContent) {
    takeHandler()?(content)
  }

  /// The system's handler, once; nil when it was used already.
  private func takeHandler() -> ((UNNotificationContent) -> Void)? {
    lock.withLock {
      defer { contentHandler = nil }
      return contentHandler
    }
  }

  /// The key taps are signed with. Without it the notification has no tap.
  private static func tapKey(_ appGroup: String) -> PushTapKey? {
    do {
      return try PushTapKey.load(accessGroup: appGroup)
    } catch {
      log.error("No tap key; the notification will not open its item")
      return nil
    }
  }

  /// The decrypted notification, with the tap payload the app reads.
  private static func decrypted(
    _ original: UNNotificationContent,
    delivery: PushDelivery,
    tapKey: PushTapKey?,
    repeated: Bool = false
  ) -> UNMutableNotificationContent {
    let content = mutableCopy(of: original)
    let shown = delivery.presentation
    content.title = shown.title
    content.subtitle = shown.subtitle
    content.body = shown.body
    content.threadIdentifier = shown.threadIdentifier
    content.sound = shown.playsSound ? .default : nil
    content.interruptionLevel = shown.quiet ? .passive : .active
    content.userInfo = PushNotificationUserInfo.decrypted(
      original.userInfo, delivery: delivery, tapKey: tapKey, repeated: repeated)
    return content
  }

  /// A repeat of a notification already shown. It replaces that one, so it
  /// keeps the content and the tap, but makes no sound and shows no banner.
  private static func repeated(
    _ original: UNNotificationContent,
    delivery: PushDelivery,
    tapKey: PushTapKey?
  ) -> UNNotificationContent {
    let content = decrypted(original, delivery: delivery, tapKey: tapKey, repeated: true)
    content.sound = nil
    content.interruptionLevel = .passive
    return content
  }

  /// The generic alert, quiet: no sound and no banner over other work.
  private static func passive(
    _ original: UNNotificationContent,
    config: PushConfig,
    scope: String? = nil
  ) -> UNNotificationContent {
    let content = mutableCopy(of: original)
    let fallback = PushPresentation.fallback(config: config)
    // iOS already localized the relay's loc-keys from the app's
    // Localizable.strings; prefer the app's mirrored strings when it sent
    // them, since the app may run in another language than the device.
    content.title = localized(
      config.strings[PushStrings.fallbackTitle], system: original.title,
      key: "push.fallback.title", english: fallback.title)
    content.body = localized(
      config.strings[PushStrings.fallbackBody], system: original.body,
      key: "push.fallback.body", english: fallback.body)
    content.subtitle = ""
    content.sound = nil
    content.interruptionLevel = .passive
    content.relevanceScore = 0
    content.userInfo = PushNotificationUserInfo.generic(original.userInfo, scope: scope)
    return content
  }

  private static func localized(
    _ mirrored: String?,
    system: String,
    key: String,
    english: String
  ) -> String {
    if let mirrored, !mirrored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return mirrored
    }
    if !system.isEmpty, system != key { return system }
    return english
  }

  private static func mutableCopy(of content: UNNotificationContent) -> UNMutableNotificationContent {
    (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
  }
}
