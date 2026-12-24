#if os(iOS)
  import UIKit

  /// An edit sent from the page: its answer, and its words until it is taken.
  extension ChatPageContentController {
    /// Past the page: a send's answer can come once it has gone.
    private static var sentEdits = SentEdits()

    /// Sends the edited question again through the app's own edit. Its
    /// answer acts only on the session that sent it (`ComposerEditing`).
    /// Refused, the edit stays open with its words, and the refusal says why;
    /// with the chat left meanwhile, it opens again there (`SentEdits`).
    func sendEdit() {
      guard let model, let chat = model.chatId, let current = editingQuestion, editSendable,
        let session = edits.send()
      else { return }
      let words = ComposerRules.trimmed(composer.text)
      let number = Self.sentEdits.sent(
        current.messageId, original: current.original, words: words, in: chat)
      showTyping()
      showButton()
      Task { [weak self] in
        do {
          try await model.edit(current.messageId, text: words)
          Self.sentEdits.taken(number)
          guard let self, self.edits.answered(session, accepted: true) == .accepted else { return }
          self.closeEdit()
          self.transcript?.followEnd()
        } catch {
          let reason = NotSent(error)
          Self.sentEdits.refused(number)
          guard let self else { return }
          PageLog.refused("edit", error, answering: self.answering)
          guard self.edits.answered(session, accepted: false) == .refused else {
            if self.reopenEdit() { self.editRefused(reason) }
            return
          }
          self.showTyping()
          self.showButton()
          self.editRefused(reason)
        }
      }
    }

    /// Opens the shown chat's edit that was not taken, once each time the chat
    /// is shown, when its messages are there and the field is free for it.
    @discardableResult
    func reopenEdit() -> Bool {
      guard editingQuestion == nil, let model, model.status == .ready, let chat = model.chatId,
        chat == facts.chatId, editOpenedIn != model.conversation, facts.dictation == .idle,
        facts.tray.isEmpty, !facts.temporary, !facts.readOnly,
        let held = Self.sentEdits.toOpen(
          in: chat, olderRemain: model.olderRemain,
          question: { id in model.rows.first { $0.id == id }?.text })
      else { return false }
      beginEdit(held.messageId, text: held.original, words: held.words)
      return true
    }

    /// Cancel: the edit's words are not kept either.
    func giveEditUp() {
      if let editingQuestion, let chat = model?.chatId {
        Self.sentEdits.gaveUp(editingQuestion.messageId, in: chat)
      }
      cancelEdit()
    }

    /// Says why an edit did not go; it stays open with its words, which the
    /// standard page would not get (`TranscriptWords.editRefusal`). Said once
    /// nothing over the page moves, over a sheet opened meanwhile.
    private func editRefused(_ reason: NotSent) {
      guard let message = TranscriptWords(strings).editRefusal(reason) else { return }
      say(message, conversation: model?.conversation)
    }
  }
#endif
