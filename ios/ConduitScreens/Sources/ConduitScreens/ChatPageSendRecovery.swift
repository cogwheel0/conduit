#if os(iOS)
  import UIKit

  /// A refused send's text, put back into the field once Flutter's composer,
  /// which keeps the draft, can take it.
  extension ChatPageContentController {
    func putBack(_ text: String, chatId: String?) {
      guard let model else { return }
      heldText = .init(text: text, chatId: chatId, conversation: model.conversation)
      putHeldTextBack()
    }

    func putHeldTextBack() {
      // The field is the edit's: a refused message's text waits for it.
      guard editingQuestion == nil, var held = heldText, let model else { return }
      switch held.now(
        shownChat: draft.chatId, flutterChat: facts.draftChatId, flutterRead: facts.draftRead,
        flutterDraft: facts.draft,
        flutterRevision: facts.draftRevision, pageRevision: draft.revision,
        conversation: model.conversation, field: composer.text)
      {
      case .wait: return
      case .drop, .taken: heldText = nil
      case .put(let text):
        composer.text = text
        held.sentAt = edited(text)
        heldText = held
      }
    }

    /// Says why an edit did not go; it stays open with its words, which the
    /// standard page would not get (`TranscriptWords.editRefusal`). Said once
    /// nothing over the page moves, over a sheet opened meanwhile.
    func editRefused(_ reason: NotSent) {
      guard let message = TranscriptWords(strings).editRefusal(reason) else { return }
      say(message, conversation: model?.conversation)
    }

    /// Past the page, which goes as the standard page or another screen comes.
    private static var keptEdits: SentEdits?

    var sentEdits: SentEdits {
      let edits = Self.keptEdits ?? SentEdits(client)
      Self.keptEdits = edits
      return edits
    }

    /// Cancel: the edit's words are not kept either.
    func giveEditUp() {
      if let editingQuestion { sentEdits.ended(editingQuestion.messageId) }
      cancelEdit()
    }
  }
#endif
