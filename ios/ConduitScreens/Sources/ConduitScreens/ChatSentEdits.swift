import Foundation

/// The edits sent from the page, each kept by its chat until the chat has it.
/// A refused one opens again when its chat shows. Leaving the chat refuses an
/// edit still on its way (`NotSent.chatClosed`), though the app may send it
/// all the same: so it opens only while its question is still there as it was.
public struct SentEdits: Equatable, Sendable {
  public struct Held: Equatable, Sendable {
    public let messageId: String
    /// The question's words when the edit began, and the edit's own.
    public let original: String
    public let words: String
    fileprivate var refused = false
    fileprivate let number: Int
  }

  private var byChat: [String: Held] = [:]
  private var count = 0

  public init() {}

  /// Keeps an edit sent in `chat`, in place of a refused one: its number.
  public mutating func sent(_ messageId: String, original: String, words: String, in chat: String) -> Int {
    count += 1
    byChat[chat] = Held(messageId: messageId, original: original, words: words, number: count)
    return count
  }

  /// The chat has it.
  public mutating func taken(_ number: Int) { byChat = byChat.filter { $0.value.number != number } }

  public mutating func refused(_ number: Int) {
    for (chat, held) in byChat where held.number == number { byChat[chat]?.refused = true }
  }

  /// The person cancelled the edit of `messageId` in `chat`.
  public mutating func gaveUp(_ messageId: String, in chat: String) {
    if byChat[chat]?.messageId == messageId { byChat[chat] = nil }
  }

  /// The refused edit to open in `chat`, which is read and shows `question`'s
  /// words for an id. One whose question is gone went after all, unless older
  /// messages, not loaded, may hold it (`olderRemain`).
  public mutating func toOpen(in chat: String, olderRemain: Bool, question: (String) -> String?) -> Held? {
    guard let held = byChat[chat], held.refused else { return nil }
    let shown = question(held.messageId)
    if shown == nil, !olderRemain { byChat[chat] = nil }
    return shown == held.original ? held : nil
  }
}
