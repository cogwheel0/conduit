#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// The page's bar buttons (the temporary switch or Save Chat, Computer),
  /// its More menu, and what that menu opens: Share Chat and Export.
  extension ChatPageContentController {
    /// What the More menu opens (Share Chat, Export, a prompt) comes from
    /// the More button, where the person's finger is, as a popover would.
    func anchorToMore(_ controller: UIViewController) {
      guard let popover = controller.popoverPresentationController else { return }
      if let moreButton {
        popover.sourceItem = moreButton
      } else {
        popover.sourceView = view
      }
    }

    // MARK: Bar buttons

    func showBarAgain() {
      if let lastBar { showBar(lastBar.content, strings: lastBar.strings, text: lastBar.text) }
    }

    /// Computer and the temporary switch or Save Chat, as the app's bar
    /// offers them: each as a bar button, and as the same item in More.
    func barExtras(_ strings: ConduitStrings) -> [(button: UIBarButtonItem, action: UIMenuElement)] {
      var extras: [(button: UIBarButtonItem, action: UIMenuElement)] = []
      switch facts.temporaryAction {
      case .none:
        break
      case .toggle:
        let on = facts.temporary
        let symbol = on ? "circle.dashed.inset.filled" : "circle.dashed"
        let enabled = facts.temporaryActionEnabled
        let toggle = { [weak self] in
          guard let self, self.facts.temporaryActionEnabled else { return }
          self.setTemporary(!self.facts.temporary)
        }
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: symbol),
          primaryAction: UIAction { _ in toggle() }, menu: nil)
        button.isEnabled = enabled
        button.accessibilityLabel = strings.temporaryChat
        button.accessibilityValue = on ? strings.enabled : nil
        button.accessibilityTraits = on ? [.button, .selected] : .button
        let action = UIAction(title: strings.temporaryChat, image: UIImage(systemName: symbol)) { _ in toggle() }
        action.state = on ? .on : .off
        if !enabled { action.attributes = .disabled }
        extras.append((button, action))
      case .save:
        let enabled = facts.temporaryActionEnabled && !saving
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "arrow.down.doc"),
          primaryAction: UIAction { [weak self] _ in self?.saveChat() }, menu: nil)
        button.isEnabled = enabled
        button.accessibilityLabel = strings.saveChat
        let action = UIAction(title: strings.saveChat, image: UIImage(systemName: "arrow.down.doc")) {
          [weak self] _ in self?.saveChat()
        }
        if !enabled { action.attributes = .disabled }
        extras.append((button, action))
      }
      if facts.computer {
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "display"),
          primaryAction: UIAction { [weak self] _ in self?.handOff?(.openComputer) }, menu: nil)
        button.accessibilityLabel = strings.computerTitle
        let action = UIAction(title: strings.computerTitle, image: UIImage(systemName: "display")) {
          [weak self] _ in self?.handOff?(.openComputer)
        }
        extras.append((button, action))
      }
      // From the edge inward: Computer, then the switch nearest the title.
      return extras.reversed()
    }

    /// The temporary chat switch, set as the app's bar sets it
    /// (`composer.setTemporary`). It sends nothing while the core's rule
    /// says the first message's chat is still being made; the bar, which
    /// follows the app's, then shows it set. Turned on, it is said aloud.
    func setTemporary(_ on: Bool) {
      guard let model, let temporarySwitch else { return }
      let conversation = model.conversation
      let locked = chatTemporarySwitchLocked(
        chatId: facts.chatId, hasMessages: model.rows.contains { $0.notSent == nil }, temporary: facts.temporary)
      Task { [weak self] in
        do {
          guard try await temporarySwitch.set(on, locked: locked, stillShown: { model.conversation == conversation }),
            let self
          else { return }
          UISelectionFeedbackGenerator().selectionChanged()
          if on { UIAccessibility.post(notification: .announcement, argument: self.strings.temporaryChatTooltip) }
        } catch {
          // Locked, or no switch any more: the bar shows the app's switch.
          PageLog.refused("temporary", error, answering: self?.answering ?? false)
        }
      }
    }

    /// Save Chat: the services save the app's temporary chat as the app does
    /// (`chats.saveTemporary`). The chat takes its server id, and the app's
    /// bar, which this one follows, drops the button.
    func saveChat() {
      guard let client, let model, let chatId = model.chatId, !saving else { return }
      let conversation = model.conversation
      saving = true
      showBarAgain()
      Task { [weak self] in
        do {
          _ = try await client.call(Methods.ChatsSaveTemporary.self, ChatRef(id: chatId))
          guard let self else { return }
          UINotificationFeedbackGenerator().notificationOccurred(.success)
          UIAccessibility.post(notification: .announcement, argument: self.strings.chatSaved)
        } catch {
          PageLog.refused("save-chat", error, answering: self?.answering ?? false)
          if let self, model.conversation == conversation, (error as? RpcError)?.code != .sessionExpired {
            self.say(AlwaysRefusal(error)?.words(self.strings) ?? self.strings.chatSaveFailed)
          }
        }
        self?.saving = false
        self?.showBarAgain()
      }
    }

    // MARK: More

    /// The More menu: what the app's bar folded into it, the chat's items
    /// (read when the menu opens, from what the core said of the chat), and
    /// the standard chat page.
    func moreMenu(_ content: ChatPageContent, extras: [UIMenuElement]) -> UIMenu {
      let items = UIDeferredMenuElement.uncached { [weak self] done in
        guard let self else { return done([]) }
        Task { @MainActor in done(await self.moreElements()) }
      }
      // The standard chat page, for everything this page has not got yet.
      let stepAside = UIAction(
        title: content.stepAside, image: UIImage(systemName: "arrow.up.forward.app")
      ) { [weak self] _ in self?.handOff?(.stepAside) }
      var sections: [UIMenuElement] = []
      if !extras.isEmpty { sections.append(UIMenu(options: .displayInline, children: extras)) }
      sections.append(UIMenu(options: .displayInline, children: [items]))
      sections.append(UIMenu(options: .displayInline, children: [stepAside]))
      return UIMenu(children: sections)
    }

    /// The chat's items, in the core's order (`chatPageMoreItems`), bound to
    /// the chat shown as the menu opens: a pick once another chat shows does
    /// nothing.
    func moreElements() async -> [UIMenuElement] {
      guard let model else { return [] }
      let conversation = model.conversation
      let chatId = model.chatId
      var entry = ChatSettingsEntry.none
      if let client {
        // The new chat's settings are the ones the app keeps for it.
        let query = ChatSettingsQuery(chatId: chatId, openChat: chatId == nil)
        entry = (try? await client.call(Methods.ChatSettingsGet.self, query))?.entry ?? .none
      }
      guard model.conversation == conversation, model.chatId == chatId else { return [] }
      var facts = model.chatFacts
      // A Hermes chat's own items follow its session as Hermes lists it.
      if let chatId, let id = facts?.hermesSessionId, let hermesActions {
        facts?.session = await hermesActions.session(id, of: chatId)
        guard model.conversation == conversation, model.chatId == chatId else { return [] }
      }
      let items = chatPageMoreItems(facts, chatSettings: entry)
      if items.contains(.move) { await pageActions?.readFolders() }
      guard model.conversation == conversation, model.chatId == chatId else { return [] }
      if let chatId { pageActions?.bind(chatId) }
      if let chatId, let session = facts?.session { hermesActions?.bind(chatId, session: session.ref) }
      return items.compactMap { item -> UIMenuElement? in
        if let session = facts?.session {
          if let action = item.hermesAction { return hermesMenus?.element(action, session) }
          if item == .markRead || item == .markUnread { return readMark(item == .markUnread, session) }
        }
        if let action = item.rowAction {
          guard let facts, let rowMenus else { return nil }
          return rowMenus.element(action, facts.summary)
        }
        switch item {
        case .chatSettings, .chatSettingsApplied:
          return UIAction(
            title: item == .chatSettings ? strings.chatSettingsTitle : strings.chatSettingsApplied,
            image: UIImage(systemName: "slider.horizontal.3")
          ) { [weak self] _ in self?.presentChatSettings(chatId, conversation: conversation) }
        case .hermesContext:
          guard let chatId else { return nil }
          return UIAction(
            title: strings.hermesContextUsage, image: UIImage(systemName: "gauge.with.dots.needle.33percent")
          ) { [weak self] _ in self?.presentContext(chatId, conversation: conversation) }
        case .export:
          guard let chatId else { return nil }
          let json = UIAction(title: strings.chatExportJson, image: UIImage(systemName: "curlybraces")) {
            [weak self] _ in self?.export(chatId, .json, conversation: conversation)
          }
          // A Hermes chat exports its session's JSON only.
          if facts?.abilities.exportJsonOnly == true {
            json.title = strings.chatExportAction
            json.image = UIImage(systemName: "arrow.down.doc")
            return json
          }
          let markdown = UIAction(title: strings.chatExportMarkdown, image: UIImage(systemName: "doc.plaintext")) {
            [weak self] _ in self?.export(chatId, .markdown, conversation: conversation)
          }
          // Only Open WebUI could read a backup of a Direct or LibreChat chat.
          if facts?.abilities.exportMarkdownOnly == true {
            markdown.title = strings.chatExportAction
            markdown.image = UIImage(systemName: "arrow.down.doc")
            return markdown
          }
          return UIMenu(
            title: strings.chatExportAction, image: UIImage(systemName: "arrow.down.doc"),
            children: [json, markdown])
        default:
          return nil
        }
      }
    }

    /// Mark as Read or Unread, on the gateway, which keeps it for every app.
    func readMark(_ unread: Bool, _ session: HermesSessionDto) -> UIMenuElement {
      UIAction(
        title: unread ? strings.markAsUnread : strings.markAsRead,
        image: UIImage(systemName: unread ? "message.badge" : "message")
      ) { [weak self] _ in
        guard let actions = self?.hermesActions else { return }
        Task { await actions.setUnread(session.ref, unread) }
      }
    }

    // MARK: Export

    /// Export: the core reads the chat's stored copy as a file, written here
    /// under a fresh folder and handed to the share sheet, then removed.
    func export(_ chatId: String, _ format: ChatExportFormat, conversation: Int) {
      guard let client, let model, model.conversation == conversation,
        let actions = pageActions, let owner = actions.owner(of: chatId)
      else { return }
      Task { [weak self] in
        do {
          let file = try await client.call(
            Methods.ChatsExport.self, ExportChat(chatId: chatId, format: format))
          guard let self, actions.stillOwns(owner) else { return }
          self.deliver(file)
        } catch {
          PageLog.refused("export", error, answering: self?.answering ?? false)
          guard let self, actions.stillOwns(owner), (error as? RpcError)?.code != .sessionExpired
          else { return }
          self.say(AlwaysRefusal(error)?.words(self.strings) ?? self.strings.chatExportFailed)
        }
      }
    }

    func deliver(_ file: ChatExportFile) {
      guard let name = ExportFileName.safe(file.fileName) else {
        say(strings.chatExportFailed)
        return
      }
      let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("chat-export-\(UUID().uuidString)", isDirectory: true)
      let url = folder.appendingPathComponent(name)
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(file.content.utf8).write(to: url, options: .completeFileProtection)
      } catch {
        try? FileManager.default.removeItem(at: folder)
        say(strings.chatExportFailed)
        return
      }
      let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: folder) }
      presentShareSheet(sheet)
      if file.hasUnsyncedChanges { say(strings.chatExportUnsentNote) }
    }

    // MARK: Share

    /// Share Chat: what the chat's server holds for its link and whether this
    /// account may make one (`chats.share`, read), then the sheet. The flow
    /// acts for the chat and account it began on (`ChatPageActions.Owner`):
    /// nothing is sent, copied or handed on once the page shows another, and
    /// its sheets close when the chat changes.
    func share(_ chatId: String) {
      guard let actions = pageActions, let owner = actions.owner(of: chatId) else { return }
      Task { [weak self] in
        do {
          guard let share = try await actions.readShare(owner) else { return }
          self?.showShareSheet(share, owner)
        } catch {
          self?.shareFailed(error, owner, words: \.chatShareFailed)
        }
      }
    }

    func shareFailed(_ error: Error, _ owner: ChatPageActions.Owner, words: KeyPath<ConduitStrings, String>) {
      PageLog.refused("share", error, answering: answering)
      guard pageActions?.stillOwns(owner) == true, (error as? RpcError)?.code != .sessionExpired else { return }
      say(AlwaysRefusal(error)?.words(strings) ?? strings[keyPath: words])
    }

    /// Presents one of the share flow's sheets, recorded so that it closes
    /// when the page's chat changes.
    func presentShareSheet(_ sheet: UIViewController) {
      chatOpened.add(sheet)
      anchorToMore(sheet)
      presentOnTop(sheet)
    }

    func showShareSheet(_ share: ChatShare, _ owner: ChatPageActions.Owner, copied: Bool = false) {
      guard pageActions?.stillOwns(owner) == true else { return }
      if let why = share.unavailable {
        let words: String =
          switch why {
          case .onDevice: strings.chatShareUnavailableOnDevice
          case .temporary: strings.chatShareUnavailableTemporary
          case .hermes: strings.chatShareUnavailableHermes
          case .readOnly: strings.chatShareUnavailableReadOnly
          case .unsent: strings.chatShareUnavailableUnsent
          case .unknown: strings.chatShareFailed
          }
        say(words)
        return
      }
      let rows = chatShareSheetRows(share)
      guard !rows.isEmpty else {
        say(strings.chatShareFailed)
        return
      }
      let linked = !(share.shareId ?? "").isEmpty
      let sheet = UIAlertController(
        title: strings.shareChat,
        message: copied ? strings.sharedChatCopied : linked ? strings.shareChatExisting : strings.shareChatDescription,
        preferredStyle: .actionSheet)
      for row in rows {
        sheet.addAction(shareAction(row, share, owner))
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      presentShareSheet(sheet)
    }

    func shareAction(_ row: ChatShareSheetRow, _ share: ChatShare, _ owner: ChatPageActions.Owner)
      -> UIAlertAction
    {
      switch row {
      case .copyLink, .updateAndCopyLink:
        return UIAlertAction(title: row == .copyLink ? strings.copyLink : strings.updateAndCopyLink, style: .default) {
          [weak self] _ in self?.publish(share, owner, thenShare: false)
        }
      case .shareLink:
        return UIAlertAction(title: strings.shareSystemSheet, style: .default) { [weak self] _ in
          self?.publish(share, owner, thenShare: true)
        }
      case .copyLinkAsIs:
        return UIAlertAction(title: strings.copyLink, style: .default) { [weak self] _ in
          guard let self, self.pageActions?.stillOwns(owner) == true, let url = share.url else { return }
          UIPasteboard.general.string = url
          self.copied()
        }
      case .shareLinkAsIs:
        return UIAlertAction(title: strings.shareSystemSheet, style: .default) { [weak self] _ in
          guard let self, self.pageActions?.stillOwns(owner) == true, let url = share.url else { return }
          self.systemShare(url)
        }
      case .audience:
        return UIAlertAction(title: strings.chatShareAudience, style: .default) { [weak self] _ in
          self?.chooseAudience(share, owner)
        }
      case .deleteLink:
        return UIAlertAction(title: strings.shareChatDeleteLink, style: .destructive) { [weak self] _ in
          guard let self, let actions = self.pageActions else { return }
          Task { [weak self] in
            do {
              guard try await actions.unshare(owner), let self else { return }
              UINotificationFeedbackGenerator().notificationOccurred(.success)
              UIAccessibility.post(notification: .announcement, argument: self.strings.sharedLinkDeleted)
            } catch {
              self?.shareFailed(error, owner, words: \.deleteSharedLinkFailed)
            }
          }
        }
      }
    }

    /// Makes or updates the link, then copies it, or hands it to the share
    /// sheet. A first link whose audience can be chosen brings the sheet back,
    /// as the app's does, so who may open it can be chosen at once.
    func publish(_ share: ChatShare, _ owner: ChatPageActions.Owner, thenShare: Bool) {
      guard let actions = pageActions else { return }
      let first = (share.shareId ?? "").isEmpty
      Task { [weak self] in
        do {
          guard let made = try await actions.publish(share, owner), let self, let url = made.url else { return }
          if thenShare {
            self.systemShare(url)
          } else {
            UIPasteboard.general.string = url
            if first, made.audienceOffered {
              UINotificationFeedbackGenerator().notificationOccurred(.success)
              self.showShareSheet(made, owner, copied: true)
            } else {
              self.copied()
            }
          }
        } catch {
          self?.shareFailed(error, owner, words: \.chatShareFailed)
        }
      }
    }

    func copied() {
      UINotificationFeedbackGenerator().notificationOccurred(.success)
      UIAccessibility.post(notification: .announcement, argument: strings.sharedChatCopied)
    }

    func systemShare(_ link: String) {
      let item: Any = URL(string: link) ?? link
      let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
      presentShareSheet(sheet)
    }

    /// Who may open the link: the audience alone, as the Mac offers it.
    /// People and groups given access are kept.
    func chooseAudience(_ share: ChatShare, _ owner: ChatPageActions.Owner) {
      guard pageActions?.stillOwns(owner) == true else { return }
      let current = share.audience.map(audienceLabel) ?? strings.resourceSharingLoadFailed
      let sheet = UIAlertController(
        title: strings.chatShareAudience, message: current, preferredStyle: .actionSheet)
      for audience in [ShareAudience.private, .public, .open] {
        sheet.addAction(
          UIAlertAction(title: audienceLabel(audience), style: .default) { [weak self] _ in
            self?.setAudience(audience, of: share, owner)
          })
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      presentShareSheet(sheet)
    }

    func setAudience(_ audience: ShareAudience, of share: ChatShare, _ owner: ChatPageActions.Owner) {
      guard let actions = pageActions, share.audience != audience else { return }
      Task { [weak self] in
        do {
          guard let now = try await actions.setAudience(audience, owner), let self else { return }
          UIAccessibility.post(
            notification: .announcement, argument: now.audience.map(self.audienceLabel) ?? "")
        } catch {
          self?.shareFailed(error, owner, words: \.chatShareFailed)
        }
      }
    }

    /// The audience as the access sheet names it; never "only people added"
    /// for one that could not be read.
    func audienceLabel(_ audience: ShareAudience) -> String {
      switch audience {
      case .private: strings.libraryAccessOnlyPeopleAdded
      case .public: strings.libraryAccessEveryoneOnServer
      case .open: strings.libraryAccessAnyoneWithLink
      case .unknown: strings.resourceSharingLoadFailed
      }
    }
  }
#endif
