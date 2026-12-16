import Foundation

/// Whether a notification of this device's is its own reminder for the same
/// calendar occurrence a `calendar` push alerts: the app schedules reminders
/// itself, with a JSON payload (`scope`, `event`, `start`) under `payload` in
/// their `userInfo`. A push and a reminder for one occurrence alert once.
public enum CalendarReminderMatch {
  public static func isReminder(
    for payload: PushPayload,
    scope: String,
    userInfo: [AnyHashable: Any]
  ) -> Bool {
    guard payload.kind == .calendar,
      let event = payload.ids["event"], let start = payload.ids["start"].flatMap(Int.init),
      let text = userInfo["payload"] as? String,
      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
      let fields = object as? [String: Any],
      fields["calendarReminder"] is String
    else { return false }
    return fields["scope"] as? String == scope
      && fields["event"] as? String == event
      && (fields["start"] as? NSNumber)?.int64Value == Int64(start)
  }
}
