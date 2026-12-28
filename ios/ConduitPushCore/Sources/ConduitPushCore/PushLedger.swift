import Foundation

/// The outcome of claiming a dedup key for a push.
public enum PushClaim: Equatable {
  /// Nobody showed this notification yet.
  case claimed
  /// The app claimed it for a notification it posts itself under this id,
  /// which has alerted. The push takes over: remove the local copy and show
  /// this one passively, in the list only.
  case replacesLocal(String)
  /// The app claimed it for a reminder under this id that has not alerted
  /// yet, or that it never said the system has. The push alerts instead:
  /// remove the reminder.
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
    /// The app meant to hand this reminder over, and has not said yet that
    /// the system took it. An entry without the mark was handed over.
    public var planned: Bool

    public init(
      claimedAt: Double, localNotificationId: String?, pushDelivered: Bool = false,
      alertsAt: Double? = nil, planned: Bool = false
    ) {
      self.claimedAt = claimedAt
      self.localNotificationId = localNotificationId
      self.pushDelivered = pushDelivered
      self.alertsAt = alertsAt
      self.planned = planned
    }

    private enum CodingKeys: String, CodingKey {
      case claimedAt, localNotificationId, pushDelivered, alertsAt, planned
    }

    /// Ledgers written before `pushDelivered` or `planned` existed still read.
    public init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        claimedAt: try container.decode(Double.self, forKey: .claimedAt),
        localNotificationId: try container.decodeIfPresent(String.self, forKey: .localNotificationId),
        pushDelivered: try container.decodeIfPresent(Bool.self, forKey: .pushDelivered) ?? false,
        alertsAt: try container.decodeIfPresent(Double.self, forKey: .alertsAt),
        planned: try container.decodeIfPresent(Bool.self, forKey: .planned) ?? false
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
  /// The subscriptions (by sid) the app removed whose key is still there,
  /// with when (Unix milliseconds). Changed and read only under `file`'s
  /// lock, which is the barrier between the app's sign-out and the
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

  /// Removes subscription `sid`, as a sign-out or push turned off does.
  /// Marked first, under the lock the extension hands content over in: from
  /// here no push of it is shown, even one already decrypted. The mark stays
  /// only while the key does (its deletion failed); a removed key is enough.
  /// Without the lock the key still goes, unmarked.
  public func removeSubscription(sid: String, from keys: PushKeyStore) throws {
    do {
      try file.withLock {
        var marks = try marksLocked(keys)
        marks[sid] = nowMillis()
        try removed.replace(with: marks)
        try keys.delete(sid: sid)
        if let live = try? Set(keys.sids()) {
          try? removed.replace(with: marks.filter { live.contains($0.key) })
        }
      }
    } catch {
      try keys.delete(sid: sid)
    }
  }

  /// The subscriptions setup may use: every one in `keys` but those marked
  /// removed, whose deletion is tried again here. A marked one is never
  /// offered again, so it can't become the one in use while its pushes stay
  /// unshown. Without the lock, or without a list it can read or repair,
  /// none is offered.
  public func liveSubscriptions(from keys: PushKeyStore) throws -> [PushKeyRecord] {
    let marked: Set<String>
    do {
      marked = try file.withLock {
        var marks = try marksLocked(keys)
        for sid in marks.keys where (try? keys.delete(sid: sid)) != nil {
          marks[sid] = nil
        }
        try removed.replace(with: marks)
        return Set(marks.keys)
      }
    } catch {
      return []
    }
    return try keys.all().filter { !marked.contains($0.sid) }
  }

  /// The marks, under the lock. A list that is there but can't be read may
  /// have marked any subscription on the device: each one is deleted, and
  /// the list is written again with a mark for every key still there. Throws
  /// when the keys can't be listed, leaving the list as it is.
  private func marksLocked(_ keys: PushKeyStore) throws -> [String: Int64] {
    if let marks = try? removed.readIfReadable() { return marks }
    let stamp = nowMillis()
    var marks: [String: Int64] = [:]
    for sid in try keys.sids() where (try? keys.delete(sid: sid)) == nil {
      marks[sid] = stamp
    }
    try removed.replace(with: marks)
    return marks
  }

  private func nowMillis() -> Int64 {
    Int64((now().timeIntervalSince1970 * 1000).rounded())
  }

  /// Runs `body` under the lock with whether subscription `sid` was marked
  /// removed. Throws when the lock can't be taken or the marks can't be
  /// read: nothing then says the subscription is still there.
  func whileRemovalsHeld<Result>(
    waitingAtMost wait: TimeInterval? = nil,
    _ body: (_ wasRemoved: (_ sid: String) -> Bool) throws -> Result
  ) throws -> Result {
    try file.withLock(waitingAtMost: wait) {
      let marks = try removed.readIfReadable()
      return try body { marks[$0] != nil }
    }
  }

  /// Claims `key` for the app's reminder under `localNotificationId`, which
  /// alerts at `alertsAt`. The first claim under an id says it is planned,
  /// the next that the system has it. Until it has, and until it alerts, a
  /// push takes the claim over and alerts. True when the reminder may be
  /// handed over, or stay: the key was free, or held by the app's own
  /// reminder, planned or pending.
  public func claimReminder(_ key: String, localNotificationId: String, alertsAt: Date) throws -> Bool {
    try mutate { entries, timestamp in
      let again = entries[key]?.localNotificationId == localNotificationId
      if let existing = entries[key] {
        guard existing.heldByApp,
          again || existing.planned || (existing.alertsAt ?? 0) > timestamp
        else { return false }
      }
      entries[key] = Entry(
        claimedAt: timestamp, localNotificationId: localNotificationId,
        alertsAt: alertsAt.timeIntervalSince1970, planned: !again)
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
    try claimForPushStamped(key).claim
  }

  /// [claimForPush], with the time a new claim was made under, so the push
  /// can give back that claim alone ([releasePushClaim]).
  func claimForPushStamped(_ key: String) throws -> (claim: PushClaim, claimedAt: Double?) {
    try mutate { entries, timestamp in
      guard var existing = entries[key] else {
        entries[key] = Entry(claimedAt: timestamp, localNotificationId: nil)
        return (.claimed, timestamp)
      }
      return (Self.claimExisting(&existing, key, &entries, timestamp), nil)
    }
  }

  private static func claimExisting(
    _ existing: inout Entry, _ key: String, _ entries: inout [String: Entry], _ timestamp: Double
  ) -> PushClaim {
    guard let localId = existing.localNotificationId, !existing.pushDelivered else {
      return .duplicate
    }
    // Nobody said the system has it: it may never alert.
    if existing.planned { return .takesOverPending(localId) }
    // A reminder still to alert keeps the claim: one due within the lead
    // alerts itself, and a take-over is recorded by `takeOverLocked` with
    // the hand-over to iOS.
    if let alertsAt = existing.alertsAt, alertsAt > timestamp {
      return alertsAt > timestamp + takeOverLead
        ? .takesOverPending(localId) : .reminderAlertsSoon(localId)
    }
    // The id stays, so the app's second claim can find out its copy lost.
    existing.pushDelivered = true
    entries[key] = existing
    return .replacesLocal(localId)
  }

  /// Gives back the claim a push made at `claimedAt` and never showed, so a
  /// repeat of it alerts. A claim made at another time, or one the app
  /// holds, stays.
  func releasePushClaim(_ key: String, claimedAt: Double, waitingAtMost wait: TimeInterval?) throws {
    try mutate(waitingAtMost: wait) { entries, _ in
      guard let existing = entries[key], existing.localNotificationId == nil,
        !existing.pushDelivered, existing.claimedAt == claimedAt
      else { return }
      entries[key] = nil
    }
  }

  /// Records that a push alerts for `key` in place of the app's reminder, and
  /// returns the id it is under: the app may have set it anew since the push
  /// found it, or given its claim up. Under the lock ([whileRemovalsHeld]),
  /// with the hand-over to iOS.
  @discardableResult
  func takeOverLocked(_ key: String) throws -> String? {
    var id: String?
    try file.updateLocked { entries in
      guard var existing = entries[key] else {
        entries[key] = Entry(
          claimedAt: now().timeIntervalSince1970, localNotificationId: nil, pushDelivered: true)
        return
      }
      guard existing.heldByApp else { return }
      existing.pushDelivered = true
      existing.planned = false
      entries[key] = existing
      id = existing.localNotificationId
    }
    return id
  }

  /// A snapshot of the ledger, for diagnostics and tests.
  public func entries() -> [String: Entry] {
    file.read()
  }

  private func mutate<Result>(
    waitingAtMost wait: TimeInterval? = nil, _ body: (inout [String: Entry], Double) -> Result
  ) throws -> Result {
    try file.update(waitingAtMost: wait) { entries in
      // Read under the lock: a reminder may alert while another process holds it.
      let timestamp = now().timeIntervalSince1970
      entries = entries.filter { $0.value.claimedAt >= timestamp - Self.retention(of: $0.key) }
      return body(&entries, timestamp)
    }
  }
}
