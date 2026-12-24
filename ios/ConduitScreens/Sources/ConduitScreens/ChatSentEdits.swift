import Foundation

/// The words of edits sent from the page, by message id, until the chat has
/// them. Leaving the chat refuses an edit still on its way, though the app may
/// send it all the same: so they are only offered, when the person taps Edit
/// on a message that is still as it was.
@MainActor
final class SentEdits {
  private var kept: [String: (original: String, words: String)] = [:]
  private var watching: AnyObject?

  init(_ client: ScreenHostClient?) {
    // Another account's words are nobody's here.
    watching = client?.watch { [weak self] event in
      if case .event(_, .success(.accountsChanged)) = event { self?.kept = [:] }
    }
  }

  func sent(_ messageId: String, original: String, words: String) {
    kept[messageId] = (original, words)
  }

  /// The chat has the edit, or the person cancelled it.
  func ended(_ messageId: String) { kept[messageId] = nil }

  /// What an edit of the message, which now reads `text`, starts with.
  func start(_ messageId: String, text: String) -> String {
    if let edit = kept[messageId], edit.original == text { return edit.words }
    kept[messageId] = nil
    return text
  }
}
