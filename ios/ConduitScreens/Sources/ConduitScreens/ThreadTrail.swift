/// The way back from a sub-agent's chat that a report's Thread opened: the
/// chat it was opened from, and the row at the top of that chat's list then,
/// where the list lands again. The page keeps it; the host never hears of it.
public struct ThreadTrail: Equatable, Sendable {
  public var from: String
  public var to: String
  public var topRow: String?

  public init(from: String, to: String, topRow: String?) {
    self.from = from
    self.to = to
    self.topRow = topRow
  }

  /// Whether the page offers Back while it shows `chatId`: the chat Thread
  /// opened.
  public func backShows(on chatId: String?) -> Bool { chatId == to }

  /// `trail` while the page shows `chatId`: kept on the chat it was opened
  /// from (until the opened one arrives) and on the opened one; gone once
  /// any other chat shows.
  public static func kept(_ trail: ThreadTrail?, showing chatId: String?) -> ThreadTrail? {
    guard let trail, chatId == trail.from || chatId == trail.to else { return nil }
    return trail
  }
}
