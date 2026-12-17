import Foundation

/// Keys of `PushConfig.strings`, the localized text Dart mirrors for the
/// extension, with the English text used until it does.
public enum PushStrings {
  public static let fallbackTitle = "fallbackTitle"
  public static let fallbackBody = "fallbackBody"
  public static let replyTitle = "replyTitle"
  public static let replyFailedTitle = "replyFailedTitle"
  public static let replyFailedBody = "replyFailedBody"
  public static let channelTitle = "channelTitle"
  public static let cronTitle = "cronTitle"
  public static let cronFailedBody = "cronFailedBody"
  public static let testTitle = "testTitle"
  public static let testBody = "testBody"
  public static let waitingTitle = "waitingTitle"
  public static let waitingBody = "waitingBody"
  public static let calendarTitle = "calendarTitle"
  /// "Starts at {time}": the device fills in the start, in its own clock.
  public static let calendarStartsAt = "calendarStartsAt"

  public static let english: [String: String] = [
    fallbackTitle: "Conduit",
    fallbackBody: "New notification",
    replyTitle: "New reply",
    replyFailedTitle: "Reply failed",
    replyFailedBody: "The reply couldn't be completed.",
    channelTitle: "New message",
    cronTitle: "Scheduled task",
    cronFailedBody: "The scheduled task failed.",
    testTitle: "Push notifications work",
    testBody: "This test notification was decrypted on your device.",
    waitingTitle: "A chat is waiting",
    waitingBody: "Waiting for your answer",
    calendarTitle: "Untitled Event",
    calendarStartsAt: "Starts at {time}",
  ]

  /// The localized string for `key`, or the English one.
  public static func text(_ key: String, in config: PushConfig) -> String {
    if let localized = config.strings[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !localized.isEmpty
    {
      return localized
    }
    return english[key] ?? ""
  }
}

/// What a decrypted push looks like on screen.
public struct PushPresentation: Equatable {
  public var title: String
  public var subtitle: String
  public var body: String
  public var threadIdentifier: String
  public var playsSound: Bool
  /// Shown without a banner (passive), as a late waiting prompt is.
  public var quiet: Bool

  /// A waiting prompt older than this has very likely expired on its
  /// server (Hermes gives up after 300 s by default).
  public static let waitingFreshFor: TimeInterval = 15 * 60

  public init(
    title: String,
    subtitle: String,
    body: String,
    threadIdentifier: String,
    playsSound: Bool,
    quiet: Bool = false
  ) {
    self.title = title
    self.subtitle = subtitle
    self.body = body
    self.threadIdentifier = threadIdentifier
    self.playsSound = playsSound
    self.quiet = quiet
  }

  public static func make(
    payload: PushPayload,
    scope: String,
    config: PushConfig,
    now: Date = Date(),
    timeZone: TimeZone = .current,
    locale: Locale = .current
  ) -> PushPresentation {
    let text = { (key: String) in PushStrings.text(key, in: config) }
    let title: String
    let body: String
    var quiet = false
    switch payload.kind {
    case .test:
      title = text(PushStrings.testTitle)
      body = text(PushStrings.testBody)
    case .reply:
      title = payload.title.isEmpty ? text(PushStrings.replyTitle) : payload.title
      body = payload.body
    case .replyFailed:
      title = payload.title.isEmpty ? text(PushStrings.replyFailedTitle) : payload.title
      body = payload.body.isEmpty ? text(PushStrings.replyFailedBody) : payload.body
    case .channel:
      title = payload.title.isEmpty ? text(PushStrings.channelTitle) : payload.title
      switch (payload.author, payload.body.isEmpty) {
      case let (author?, false): body = "\(author): \(payload.body)"
      case let (author?, true): body = author
      case (nil, _): body = payload.body
      }
    case .cron:
      title = payload.title.isEmpty ? text(PushStrings.cronTitle) : payload.title
      body = payload.body
    case .cronFailed:
      // Never the server's text: the error stays on the server.
      title = payload.title.isEmpty ? text(PushStrings.cronTitle) : payload.title
      body = text(PushStrings.cronFailedBody)
    case .waiting:
      // Never the server's text: the prompt itself stays on the server.
      title = payload.title.isEmpty ? text(PushStrings.waitingTitle) : payload.title
      body = text(PushStrings.waitingBody)
      if let sent = payload.timestamp {
        quiet = now.timeIntervalSince1970 - TimeInterval(sent) > waitingFreshFor
      }
    case .calendar:
      // Never the server's text: the device writes when it starts.
      title = payload.title.isEmpty ? text(PushStrings.calendarTitle) : payload.title
      if let start = payload.ids["start"].flatMap(Int.init) {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let time = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(start / 1_000_000_000)))
        body = text(PushStrings.calendarStartsAt).replacingOccurrences(of: "{time}", with: time)
      } else {
        body = ""
      }
    }

    var subtitle = ""
    if config.showScopeLabel, let label = config.scopeLabels[scope], !label.isEmpty {
      subtitle = label
    }

    return PushPresentation(
      title: title,
      subtitle: subtitle,
      body: body,
      // Scoped like Android's group, so the same chat id in two accounts
      // never shares a thread.
      threadIdentifier: payload.group.map { "\(scope)|\($0)" } ?? scope,
      playsSound: config.sound && !quiet,
      quiet: quiet
    )
  }

  /// The generic text shown for a push that is not shown with content.
  public static func fallback(config: PushConfig) -> (title: String, body: String) {
    (
      PushStrings.text(PushStrings.fallbackTitle, in: config),
      PushStrings.text(PushStrings.fallbackBody, in: config)
    )
  }
}
