#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A chat row's context menu, VoiceOver actions, swipes (on the
  /// full-screen archived chats only) and the prompts they lead to. What a
  /// row offers is `chatRowActions`; each action goes to `target`. On the
  /// chat list, folder rows have theirs too (`folderRowActions`).
  @MainActor
  final class ChatRowMenus {
    private weak var target: ChatRowActing?
    /// What a folder's menu acts on: the chat list's, as the archived
    /// chats have no folder rows.
    private weak var folderTarget: ChatListModel?
    weak var presenter: UIViewController?
    /// How the native chat page presents a prompt: over whatever is up over
    /// it already (a notice, one of the app's sheets). Nil: from `presenter`.
    var presentOnTop: ((UIViewController) -> Void)?
    var strings = ConduitStrings(languageTag: nil)
    var colors: ChatListColors?

    init(target: ChatRowActing, presenter: UIViewController) {
      self.target = target
      self.presenter = presenter
      folderTarget = target as? ChatListModel
    }

    // MARK: What a row offers

    func menu(_ chat: ChatSummary, _ actions: [ChatRowAction]) -> UIMenu {
      UIMenu(children: actions.map { element($0, chat) })
    }

    /// One action of a chat's menu, as its row's menu has it.
    func element(_ action: ChatRowAction, _ chat: ChatSummary) -> UIMenuElement {
      if action == .move { return moveMenu(chat) }
      let (title, symbol) = label(action)
      return UIAction(
        title: title, image: UIImage(systemName: symbol),
        attributes: action == .delete ? .destructive : []
      ) { [weak self] _ in self?.perform(action, chat) }
    }

    /// Archive (or unarchive) from the leading edge, which a full swipe
    /// does; delete from the trailing edge, which asks first.
    func swipes(_ chat: ChatSummary, _ actions: [ChatRowAction], leading: Bool)
      -> UISwipeActionsConfiguration?
    {
      let swipes = chatRowSwipes(actions)
      guard let action = leading ? swipes.leading : swipes.trailing else { return nil }
      let (title, symbol) = label(action)
      let deletes = action == .delete
      let item = UIContextualAction(style: deletes ? .destructive : .normal, title: title) {
        [weak self] _, _, done in
        self?.perform(action, chat)
        // A delete waits for the person's answer; an archive takes the row
        // off at once, and puts it back if refused.
        done(!deletes)
      }
      item.image = UIImage(systemName: symbol)
      item.backgroundColor = deletes ? colors?.destructive : colors?.primary
      let configuration = UISwipeActionsConfiguration(actions: [item])
      configuration.performsFirstActionWithFullSwipe = !deletes
      return configuration
    }

    /// The menu as VoiceOver's actions on the row. Move opens a sheet, as a
    /// menu cannot.
    func accessibilityActions(_ chat: ChatSummary, _ actions: [ChatRowAction])
      -> [UIAccessibilityCustomAction]
    {
      actions.map { action in
        UIAccessibilityCustomAction(name: label(action).title) { [weak self] _ in
          guard let self else { return false }
          if action == .move { self.presentMoveSheet(chat) } else { self.perform(action, chat) }
          return true
        }
      }
    }

    private func label(_ action: ChatRowAction) -> (title: String, symbol: String) {
      switch action {
      case .pin: (strings.pin, "pin")
      case .unpin: (strings.unpin, "pin.slash")
      case .archive: (strings.archive, "archivebox")
      case .unarchive: (strings.unarchive, "archivebox.fill")
      case .share: (strings.shareChat, "square.and.arrow.up")
      case .rename: (strings.rename, "pencil")
      case .generateTitle: (strings.generateTitle, "sparkles")
      case .markUnread: (strings.markAsUnread, "message.badge")
      case .duplicate: (strings.libreChatDuplicateChat, "plus.square.on.square")
      case .move: (strings.move, "folder")
      case .delete: (strings.delete, "trash")
      }
    }

    /// A context menu's lift and return in the shape of the row's
    /// highlight, inset from the list's sides: the whole cell, lifted
    /// slightly larger, would spill over the page beside the drawer.
    static func preview(of cell: UICollectionViewCell?) -> UITargetedPreview? {
      guard let cell = cell as? SidebarRowCell else { return nil }
      let parameters = UIPreviewParameters()
      parameters.visiblePath = cell.highlightPath
      parameters.backgroundColor = cell.liftBackground
      return UITargetedPreview(view: cell, parameters: parameters)
    }

    // MARK: Acting

    private func perform(_ action: ChatRowAction, _ chat: ChatSummary) {
      guard let target else { return }
      let id = chat.id
      switch action {
      case .pin: Task { await target.setPinned(id, true) }
      case .unpin: Task { await target.setPinned(id, false) }
      case .archive: Task { await target.setArchived(id, true) }
      case .unarchive: Task { await target.setArchived(id, false) }
      case .share: Task { await target.share(id) }
      case .rename: promptRename(chat)
      case .generateTitle: Task { await target.generateTitle(id) }
      case .markUnread: Task { await target.markUnread(id) }
      case .duplicate: Task { await target.duplicate(id) }
      case .move: presentMoveSheet(chat)
      case .delete: confirmDelete(id)
      }
    }

    /// Move's choices, as the sidebar's sheet lists them: New Folder, No
    /// Folder for a chat in one, then the writable folders.
    private func moveChoices(_ chat: ChatSummary) -> [(title: String, symbol: String, act: () -> Void)] {
      guard let target else { return [] }
      let id = chat.id
      var choices: [(String, String, () -> Void)] = [
        (strings.newFolder, "folder.badge.plus", { [weak self] in self?.promptNewFolder(id) })
      ]
      if chat.folderId != nil {
        choices.append((strings.noFolder, "folder.badge.minus", { Task { await target.move(id, to: nil) } }))
      }
      for folder in ArchivedChatsModel.moveTargets(for: chat, in: target.folders) {
        choices.append(
          (folder.path.joined(separator: " › "), "folder", { Task { await target.move(id, to: folder.id) } }))
      }
      return choices
    }

    private func moveMenu(_ chat: ChatSummary) -> UIMenu {
      UIMenu(
        title: strings.move, image: UIImage(systemName: "folder"),
        children: moveChoices(chat).map { choice in
          UIAction(title: choice.title, image: UIImage(systemName: choice.symbol)) { _ in choice.act() }
        })
    }

    private func presentMoveSheet(_ chat: ChatSummary) {
      let sheet = UIAlertController(title: strings.move, message: nil, preferredStyle: .actionSheet)
      for choice in moveChoices(chat) {
        sheet.addAction(UIAlertAction(title: choice.title, style: .default) { _ in choice.act() })
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      present(sheet)
    }

    private func confirmDelete(_ id: String) {
      let alert = UIAlertController(
        title: strings.deleteChatTitle, message: strings.deleteChatMessage, preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: strings.delete, style: .destructive) { [weak target] _ in
          guard let target else { return }
          Task { await target.delete(id) }
        })
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      present(alert)
    }

    private func promptRename(_ chat: ChatSummary) {
      prompt(
        title: strings.renameChat, placeholder: strings.enterChatName, text: chat.title,
        confirm: strings.save
      ) { [weak target] title in
        // The name it has, confirmed, is a choice: the core tells.
        guard let target else { return }
        Task { await target.rename(chat.id, to: title) }
      }
    }

    private func promptNewFolder(_ id: String) {
      prompt(title: strings.newFolder, placeholder: strings.folderName, text: "", confirm: strings.create) {
        [weak target] name in
        guard let target else { return }
        Task { await target.moveToNewFolder(id, named: name) }
      }
    }

    /// An alert with one text field, whose confirm button waits for text.
    private func prompt(
      title: String, placeholder: String, text: String, confirm: String,
      done: @escaping (String) -> Void
    ) {
      let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
      let save = UIAlertAction(title: confirm, style: .default) { [weak alert] _ in
        done(alert?.textFields?.first?.text ?? "")
      }
      alert.addTextField { field in
        field.placeholder = placeholder
        field.text = text
        field.clearButtonMode = .whileEditing
        field.addAction(
          UIAction { [weak field] _ in
            save.isEnabled = !(field?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          }, for: .editingChanged)
      }
      save.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      alert.addAction(save)
      alert.preferredAction = save
      present(alert)
    }

    /// Says that an action did not happen; `done` once it is read.
    func sayFailure(_ failure: ChatActionFailure, done: @escaping () -> Void) {
      let alert = UIAlertController(
        title: Self.message(failure, strings), message: nil, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.ok, style: .cancel) { _ in done() })
      present(alert)
    }

    static func message(_ failure: ChatActionFailure, _ strings: ConduitStrings) -> String {
      switch failure {
      case .archive, .unarchive: strings.failedToUpdateArchive
      case .pin: strings.failedToUpdatePin
      case .delete: strings.failedToDeleteChat
      case .rename: strings.failedToRenameChat
      case .markUnread: strings.failedToMarkChatUnread
      case .duplicate: strings.libreChatCopyFailed
      case .duplicateWhileAnswering: strings.chatBranchWaitForResponse
      case .duplicateWhileWaiting: strings.chatBranchWaitForSend
      case .move: strings.failedToMoveChat
      case .createFolder: strings.failedToCreateFolder
      case .renameFolder: strings.failedToRenameFolder
      case .moveFolder: strings.failedToMoveFolder
      case .deleteFolder: strings.failedToDeleteFolder
      case .generateTitle: strings.generateTitleFailed
      case .generateTitleNone: strings.generateTitleNone
      case .refresh: strings.failedToLoadChats
      case .unreachable: strings.unableToConnectServer
      case .refused(let refusal): refusal.words(strings)
      }
    }

    // MARK: Folders

    /// A folder row's context menu: `folderRowActions` of it.
    func folderMenu(_ folder: FolderSummary, _ actions: [FolderRowAction]) -> UIMenu {
      UIMenu(children: actions.map { action in
        if action == .move { return folderMoveMenu(folder) }
        let (title, symbol) = label(action)
        return UIAction(
          title: title, image: UIImage(systemName: symbol),
          attributes: action == .delete ? .destructive : []
        ) { [weak self] _ in self?.perform(action, folder) }
      })
    }

    /// The folder menu as VoiceOver's actions on the folder. Move opens a
    /// sheet, as a menu cannot.
    func folderAccessibilityActions(_ folder: FolderSummary, _ actions: [FolderRowAction])
      -> [UIAccessibilityCustomAction]
    {
      actions.map { action in
        UIAccessibilityCustomAction(name: label(action).title) { [weak self] _ in
          guard let self else { return false }
          if action == .move { self.presentFolderMoveSheet(folder) } else { self.perform(action, folder) }
          return true
        }
      }
    }

    /// New Folder's prompt: at the top level, or in `parentId`.
    func promptNewFolder(in parentId: String?) {
      prompt(title: strings.newFolder, placeholder: strings.folderName, text: "", confirm: strings.create) {
        [weak folderTarget] name in
        guard let folderTarget else { return }
        Task { await folderTarget.createFolder(named: name, in: parentId) }
      }
    }

    private func label(_ action: FolderRowAction) -> (title: String, symbol: String) {
      switch action {
      case .newFolder: (strings.newFolder, "folder.badge.plus")
      case .rename: (strings.rename, "pencil")
      case .move: (strings.move, "folder")
      case .delete: (strings.delete, "trash")
      }
    }

    private func perform(_ action: FolderRowAction, _ folder: FolderSummary) {
      switch action {
      case .newFolder: promptNewFolder(in: folder.id)
      case .rename: promptRenameFolder(folder)
      case .move: presentFolderMoveSheet(folder)
      case .delete: confirmDeleteFolder(folder.id)
      }
    }

    /// Move's choices, as the sidebar's Move Folder sheet lists them: Top
    /// Level for a folder in another, then `folderMoveTargets`.
    private func folderMoveChoices(_ folder: FolderSummary) -> [(title: String, symbol: String, act: () -> Void)] {
      guard let target = folderTarget else { return [] }
      let id = folder.id
      var choices: [(String, String, () -> Void)] = []
      if folderIsNested(folder) {
        choices.append(
          (strings.topLevel, "folder.badge.minus", { Task { await target.moveFolder(id, to: nil) } }))
      }
      for into in folderMoveTargets(folder, in: target.folders) {
        choices.append(
          (into.path.joined(separator: " › "), "folder", { Task { await target.moveFolder(id, to: into.id) } }))
      }
      return choices
    }

    private func folderMoveMenu(_ folder: FolderSummary) -> UIMenu {
      UIMenu(
        title: strings.moveFolder, image: UIImage(systemName: "folder"),
        children: folderMoveChoices(folder).map { choice in
          UIAction(title: choice.title, image: UIImage(systemName: choice.symbol)) { _ in choice.act() }
        })
    }

    private func presentFolderMoveSheet(_ folder: FolderSummary) {
      let sheet = UIAlertController(title: strings.moveFolder, message: nil, preferredStyle: .actionSheet)
      for choice in folderMoveChoices(folder) {
        sheet.addAction(UIAlertAction(title: choice.title, style: .default) { _ in choice.act() })
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      present(sheet)
    }

    private func promptRenameFolder(_ folder: FolderSummary) {
      prompt(title: strings.rename, placeholder: strings.folderName, text: folder.name, confirm: strings.save) {
        [weak folderTarget] name in
        guard let folderTarget, name.trimmingCharacters(in: .whitespacesAndNewlines) != folder.name
        else { return }
        Task { await folderTarget.renameFolder(folder.id, to: name) }
      }
    }

    private func confirmDeleteFolder(_ id: String) {
      let alert = UIAlertController(
        title: strings.deleteFolderTitle, message: strings.deleteFolderMessage, preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: strings.delete, style: .destructive) { [weak folderTarget] _ in
          guard let folderTarget else { return }
          Task { await folderTarget.deleteFolder(id) }
        })
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      present(alert)
    }

    private func present(_ controller: UIViewController) {
      if let presentOnTop {
        presentOnTop(controller)
        return
      }
      guard let presenter, presenter.viewIfLoaded?.window != nil else { return }
      if let popover = controller.popoverPresentationController {
        popover.sourceView = presenter.view
        popover.sourceRect = CGRect(
          x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
      }
      // Whichever list presents (the Archived panel has no override of its
      // own), the screen holding it closes this when it goes.
      presenter.recordOpened(controller)
      presenter.present(controller, animated: true)
    }
  }
#endif
