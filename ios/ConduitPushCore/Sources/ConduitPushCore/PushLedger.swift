import Foundation

/// The outcome of claiming a dedup key for a push.
public enum PushClaim: Equatable {
  /// Nobody showed this notification yet.
  case claimed
  /// The app claimed it for a notification it posts itself under this id,
  /// which has alerted. The push takes over: remove the local copy and show
  /// this one passively, in the list only.
  case replacesLocal(String)
  /// The app claimed it for a reminder scheduled under this id that has not
  /// alerted yet. The push alerts instead: remove the pending reminder.
  case takesOverPending(String)
  /// The app's reminder under this id alerts within moments: it keeps the
  /// claim and alerts, and the push is only listed.
  case reminderAlertsSoon(String)
  /// Already shown, or already taken over by a push.
  case duplicate
}

/// The outcome of the app claiming a dedup key for its own notification.
public enum PushLocalClaim: Equatable {
  /// Nobody showed this notification yet: post it.
  case claimed
  /// A push or another notification already has it.
  case taken
  /// A push took the key over after the app claimed it under this id,
  /// possibly before the app posted its copy, so there was nothing to remove
  /// then. Remove the app's copy now.
  case supersededByPush(String)
}

/// Which notifications were shown, shared by the app and the extension so a
/// reply never notifies twice (docs/push/PROTOCOL.md section 7).
///
/// Keys are app-wide dedup keys (`<scope>|<dk>`). Entries expire after three
/// days, longer than any push TTL; a calendar alert's after fifteen, because
/// the app claims one when it schedules the reminder, up to two weeks ahead.
public final class PushLedger {
  public struct Entry: Codable, Equatable {
    /// Unix seconds.
    public var claimedAt: Double
    /// The id of the notification the app posted itself, if it did.
    public var localNotificationId: String?
    /// A push for this key was shown after the app claimed it under
    /// `localNotificationId`, so the app's copy must go.
    public var pushDelivered: Bool
    /// Unix seconds when the app's scheduled reminder alerts; until then the
    /// claim is pending, not yet an alert.
    public var alertsAt: Double?

    public init(
      claimedAt: Double, localNotificationId: String?, pushDelivered: Bool = false,
      alertsAt: Double? = nil
    ) {
      self.claimedAt = claimedAt
      self.localNotificationId = localNotificationId
      self.pushDelivered = pushDelivered
      self.alertsAt = alertsAt
    }

    private enum CodingKeys: String, CodingKey {
      case claimedAt, localNotificationId, pushDelivered, alertsAt
    }

    /// Ledgers written before `pushDelivered` existed still read.
    public init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        claimedAt: try container.decode(Double.self, forKey: .claimedAt),
        localNotificationId: try container.decodeIfPresent(String.self, forKey: .localNotificationId),
        pushDelivered: try container.decodeIfPresent(Bool.self, forKey: .pushDelivered) ?? false,
        alertsAt: try container.decodeIfPresent(Double.self, forKey: .alertsAt)
      )
    }

    /// The app's own, and no push has shown it.
    var heldByApp: Bool { localNotificationId != nil && !pushDelivered }
  }

  public static let retention: TimeInterval = 3 * 24 * 60 * 60
  /// How long before its alert a pending reminder is still taken over: the
  /// extension removes it moments after this claim, but a reminder due
  /// sooner could alert first, so it is left to alert and the push listed.
  public static let takeOverLead: TimeInterval = 5
  public static let calendarRetention: TimeInterval = 15 * 24 * 60 * 60

  static func retention(of key: String) -> TimeInterval {
    key.contains("|calendar:") ? calendarRetention : retention
  }

  private let file: PushLockedJSONFile<[String: Entry]>
  /// Per scope, the creation time (Unix milliseconds) of the newest
  /// subscription the app removed: none of that scope's subscriptions made
  /// until then may show a push any more. Changed and read only under
  /// `file`'s lock, which is the barrier between the app's sign-out and the
  /// extension's hand-over.
  private let removed: PushLockedJSONFile<[String: Int64]>
  private let now: () -> Date

  public init(directory: URL, now: @escaping () -> Date = Date.init) {
    file = PushLockedJSONFile(
      url: directory.appendingPathComponent("ledger.json"),
      emptyValue: [:]
    )
    removed = PushLockedJSONFile(
      url: directory.appendingPathComponent("removed-subscriptions.json"),
      emptyValue: [:]
    )
    self.now = now
  }

  /// Makes a subscription for `scope`, as a sign-in or a setup does. Its
  /// scope's removal mark goes: every subscription it covered is gone.
  /// Without the lock it is made all the same: it is newer than the mark.
  public func createSubscription(scope: String, in keys: PushKeyStore) throws -> PushKeyRecord {
    do {
      return try file.withLock {
        try removed.update { $0[scope] = nil }
        return try keys.create(scope: scope)
      }
    } catch {
      return try keys.create(scope: scope)
    }
  }

  /// Removes subscription `sid`, as a sign-out or push turned off does.
  /// Marked first, under the lock the extension hands content over in: from
  /// here no push of it is shown, even one already decrypted.
  /// Without the lock the key still goes, unmarked.
  public func removeSubscription(sid: String, from keys: PushKeyStore) throws {
    do {
      try file.withLock {
        if let record = try? keys.record(sid: sid) {
          try markRemovedLocked(scope: record.scope, createdAtMillis: record.createdAtMillis)
        }
        try keys.delete(sid: sid)
      }
    } catch {
      try keys.delete(sid: sid)
    }
  }

  func markRemoved(scope: String, createdAtMillis: Int64) throws {
    try file.withLock { try markRemovedLocked(scope: scope, createdAtMillis: createdAtMillis) }
  }

  private func markRemovedLocked(scope: String, createdAtMillis: Int64) throws {
    try removed.update { marks in
      marks[scope] = max(marks[scope] ?? .min, createdAtMillis)
    }
  }

  /// Runs `body` under the lock with whether a subscription of `scope` made
  /// at `createdAtMillis` was removed.
  func whileRemovalsHeld<Result>(
    _ body: (_ wasRemoved: (_ scope: String, _ createdAtMillis: Int64) -> Bool) throws -> Result
  ) throws -> Result {
    try file.withLock {
      let marks = removed.read()
      return try body { scope, createdAt in createdAt <= (marks[scope] ?? .min) }
    }
  }

  /// Claims `key` for a reminder the app schedules under
  /// `localNotificationId` to alert at `alertsAt`. Until then the claim is
  /// pending: a push takes it over and alerts. True when the reminder may be
  /// handed over: the key was free, or held by the app's own pending reminder.
  public func claimReminder(_ key: String, localNotificationId: String, alertsAt: Date) throws -> Bool {
    try mutate { entries, timestamp in
      if let existing = entries[key] {
        guard existing.heldByApp,
          existing.localNotificationId == localNotificationId
            || (existing.alertsAt ?? 0) > timestamp
        else { return false }
      }
      entries[key] = Entry(
        claimedAt: timestamp, localNotificationId: localNotificationId,
        alertsAt: alertsAt.timeIntervalSince1970)
      return true
    }
  }

  /// Gives back the app's claim under `localNotificationId`, for a reminder
  /// that was not handed over or was taken back before it alerted. A claim a
  /// push took over stays.
  public func releaseReminder(_ key: String, localNotificationId: String) throws {
    try mutate { entries, _ in
      guard let existing = entries[key], existing.heldByApp,
        existing.localNotificationId == localNotificationId
      else { return }
      entries[key] = nil
    }
  }

  /// Records `key` as shown. False when a push or a local notification
  /// already claimed it.
  public func claim(_ key: String, localNotificationId: String?) throws -> Bool {
    try claimForApp(key, localNotificationId: localNotificationId) == .claimed
  }

  /// Claims `key` for a notification the app posts itself under
  /// `localNotificationId`.
  ///
  /// The app claims once before it posts and once more, with the same id,
  /// right after: a push that took the key over in between is reported then
  /// as `.supersededByPush`.
  public func claimForApp(_ key: String, localNotificationId: String?) throws -> PushLocalClaim {
    try mutate { entries, timestamp in
      guard let existing = entries[key] else {
        entries[key] = Entry(claimedAt: timestamp, localNotificationId: localNotificationId)
        return .claimed
      }
      if let localNotificationId, existing.pushDelivered,
        existing.localNotificationId == localNotificationId
      {
        return .supersededByPush(localNotificationId)
      }
      return .taken
    }
  }

  /// Claims `key` for a push. A push may replace a notification the app
  /// posted itself, once.
  public func claimForPush(_ key: String) throws -> PushClaim {
    try mutate { entries, timestamp in
      guard var existing = entries[key] else {
        entries[key] = Entry(claimedAt: timestamp, localNotificationId: nil)
        return .claimed
      }
      guard let localId = existing.localNotificationId, !existing.pushDelivered else {
        return .duplicate
      }
      // A reminder still to alert keeps the claim: one due within the lead
      // alerts itself, and a take-over is recorded by `takeOver` once the
      // push was handed to iOS.
      if let alertsAt = existing.alertsAt, alertsAt > timestamp {
        return alertsAt > timestamp + Self.takeOverLead
          ? .takesOverPending(localId) : .reminderAlertsSoon(localId)
      }
      // The id stays, so the app's second claim can find out its copy lost.
      existing.pushDelivered = true
      entries[key] = existing
      return .replacesLocal(localId)
    }
  }

  /// Records that a push alerted for `key` in place of the app's pending
  /// reminder under `localNotificationId`, once it was handed to iOS.
  public func takeOver(_ key: String, localNotificationId: String) throws {
    try mutate { entries, _ in
      guard var existing = entries[key], existing.heldByApp,
        existing.localNotificationId == localNotificationId
      else { return }
      existing.pushDelivered = true
      entries[key] = existing
    }
  }

  /// A snapshot of the ledger, for diagnostics and tests.
  public func entries() -> [String: Entry] {
    file.read()
  }

  private func mutate<Result>(
    _ body: (inout [String: Entry], Double) -> Result
  ) throws -> Result {
    try file.update { entries in
      // Read under the lock: a reminder may alert while another process holds it.
      let timestamp = now().timeIntervalSince1970
      entries = entries.filter { $0.value.claimedAt >= timestamp - Self.retention(of: $0.key) }
      return body(&entries, timestamp)
    }
  }
}
