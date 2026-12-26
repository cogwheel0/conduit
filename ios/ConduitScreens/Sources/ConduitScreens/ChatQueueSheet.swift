#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// The queue's line above the composer: "2 queued messages", then the
  /// first one's words, or that they are sending, were refused or wait for
  /// Send (on up to two lines, to be read whole). Plain, no card; one button
  /// for VoiceOver, which opens the sheet.
  final class ChatQueueRow: UIControl {
    private let symbol = UIImageView(image: UIImage(systemName: "list.bullet"))
    private let title = UILabel()
    private let detail = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))
    /// Send for messages held after a failed answer, Try Again after a
    /// refused batch.
    private let retry = UIButton(configuration: .plain())
    var onRetry: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
      symbol.tintColor = .secondaryLabel
      chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
      chevron.tintColor = .tertiaryLabel
      title.font = .preferredFont(forTextStyle: .footnote).semibold()
      detail.font = .preferredFont(forTextStyle: .footnote)
      for label in [title, detail] {
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
      }
      retry.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0)
      retry.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .footnote).semibold()
        return attributes
      }
      retry.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .primaryActionTriggered)
      retry.isHidden = true
      for view in [symbol, title, retry, chevron] as [UIView] {
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
      }
      let line = UIStackView(arrangedSubviews: [symbol, title, detail, retry, chevron])
      line.spacing = 6
      line.alignment = .center
      for view in [symbol, title, detail, chevron] { view.isUserInteractionEnabled = false }
      line.translatesAutoresizingMaskIntoConstraints = false
      addSubview(line)
      NSLayoutConstraint.activate([
        line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
        line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        line.topAnchor.constraint(equalTo: topAnchor, constant: 4),
        line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      ])
      isAccessibilityElement = true
      accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ state: QueueState, strings: ConduitStrings) {
      let line = QueueLine(state)
      title.text = strings.queuedDraftsCount(count: state.drafts.count)
      // The batch refused is the one red line; held is not an error: the
      // error is on the answer above.
      detail.textColor = if case .refused = line { .systemRed } else { .secondaryLabel }
      detail.text =
        switch line {
        case .sending: strings.queuedDraftsSending
        case .refused(let args, let text):
          TranscriptWords(strings).queueRefusal(args: args, text: text) ?? strings.queuedDraftsSendFailed
        case .held: strings.queuedDraftsHeldAfterFailure
        case .preview(let words): words
        }
      accessibilityLabel = title.text
      accessibilityValue = detail.text
      accessibilityHint = strings.queuedDraftsTitle
      let waits = state.phase == .idle && (state.admissionFailed || state.held)
      // Why the queue waits is said whole; a preview is cut.
      detail.numberOfLines = waits ? 2 : 1
      let word = state.admissionFailed ? strings.retry : strings.send
      retry.configuration?.title = word
      retry.isHidden = !waits
      accessibilityCustomActions =
        waits
        ? [
          UIAccessibilityCustomAction(name: word) { [weak self] _ in
            self?.onRetry?()
            return true
          }
        ] : nil
    }

    func waiting(_ out: Bool) { retry.isEnabled = !out }

    /// The turns a Hermes Desktop Gateway queued: their count and the
    /// first one's words. The gateway has no Send or Try Again.
    func show(hermes turns: [HermesQueuedTurnDto], strings: ConduitStrings) {
      title.text = strings.queuedDraftsCount(count: turns.count)
      detail.textColor = .secondaryLabel
      detail.numberOfLines = 1
      detail.text = turns.first?.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      accessibilityLabel = title.text
      accessibilityValue = detail.text
      accessibilityHint = strings.queuedDraftsTitle
      retry.isHidden = true
      accessibilityCustomActions = nil
    }

    /// The line is one target: a touch on its labels is the line's own, and
    /// only the Send or Try Again button inside takes its own.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      guard let hit = super.hitTest(point, with: event) else { return nil }
      return hit === retry || hit.isDescendant(of: retry) ? hit : self
    }

    /// A plain control answers no VoiceOver activation by itself.
    override func accessibilityActivate() -> Bool {
      guard isEnabled else { return false }
      sendActions(for: .touchUpInside)
      return true
    }

    override var isHighlighted: Bool {
      didSet { alpha = isHighlighted ? 0.5 : 1 }
    }
  }

  /// A list the queue sheet shows: drawn again on a change, false once
  /// nothing is left to show.
  @MainActor private protocol QueueListing: UIViewController {
    func show() -> Bool
    /// The sheet is to close: true keeps it open for now (an edit whose
    /// words have nowhere else to go).
    func closing() -> Bool
  }

  /// The queued messages, in a sheet over the page: each one's words and
  /// files, Edit, Stop & Send, Remove File and Delete; Undo in a removed
  /// one's place; and Send or Try Again when the queue waits. A Hermes
  /// Desktop Gateway's queue is its other mode: Edit where the gateway takes
  /// new words, and Delete. It closes once nothing is queued or can be put
  /// back, when the page's chat or account changes (the page's
  /// `chatOpened`), and on another Hermes connection.
  final class ChatQueueSheet: UINavigationController {
    private let list: QueueListing

    convenience init(
      queue: ChatQueueModel, strings: ConduitStrings, say: @escaping (String) -> Void,
      retry: @escaping (_ draftId: String?) -> Void
    ) {
      self.init(list: ChatQueueList(queue: queue, strings: strings, say: say, retry: retry))
    }

    /// The Hermes mode. `giveBack` puts an edit's words in the message box,
    /// and says whether it could.
    convenience init(
      hermes: HermesQueueModel, strings: ConduitStrings, say: @escaping (String) -> Void,
      giveBack: @escaping (String) -> Bool
    ) {
      self.init(list: HermesQueueList(queue: hermes, strings: strings, say: say, giveBack: giveBack))
    }

    private init(list: QueueListing) {
      self.list = list
      super.init(rootViewController: list)
      modalPresentationStyle = .pageSheet
      if let sheet = sheetPresentationController {
        sheet.detents = [.medium(), .large()]
        sheet.prefersGrabberVisible = true
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The queue changed: drawn again, or closed when nothing is left.
    func show() {
      guard list.show() else {
        close()
        return
      }
    }

    /// Closes the sheet and what it opened over itself (an editor).
    func close() {
      guard presentingViewController != nil, !isBeingDismissed, !list.closing() else { return }
      presentingViewController?.dismiss(animated: true)
    }
  }

  private final class ChatQueueList: UITableViewController, QueueListing {
    func closing() -> Bool { false }

    private enum Row: Equatable {
      case draft(QueuedDraftDto)
      case removed(QueuedDraftDto)
    }

    private let queue: ChatQueueModel
    private let strings: ConduitStrings
    private let say: (String) -> Void
    /// Send or Try Again, as the page does it; with an id, Stop & Send of that
    /// message once it has to be asked about.
    private let retry: (_ draftId: String?) -> Void
    private var state = QueueState(chatId: "")
    private var rows: [Row] = []
    /// The calls out when it was last drawn: a message with one out waits.
    private var busy: Set<String> = []
    /// Send or Try Again: the queue waits for the person.
    private var waits: Bool { state.phase == .idle && (state.admissionFailed || state.held) }

    init(
      queue: ChatQueueModel, strings: ConduitStrings, say: @escaping (String) -> Void,
      retry: @escaping (_ draftId: String?) -> Void
    ) {
      self.queue = queue
      self.strings = strings
      self.say = say
      self.retry = retry
      super.init(style: .insetGrouped)
      title = strings.queuedDraftsTitle
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
      _ = show()
    }

    /// False once nothing is queued or can be put back.
    func show() -> Bool {
      guard let state = queue.state else { return false }
      var shown = state.drafts.map(Row.draft)
      for removed in queue.removed where !state.drafts.contains(where: { $0.id == removed.draft.id }) {
        shown.insert(.removed(removed.draft), at: min(removed.index, shown.count))
      }
      guard !shown.isEmpty || queue.shows else { return false }
      // Drawn again only for a change of its own: a reload ends a swipe.
      let changed = shown != rows || state != self.state || queue.busyKeys != busy
      self.state = state
      rows = shown
      busy = queue.busyKeys
      if changed, isViewLoaded { tableView.reloadData() }
      return true
    }

    override func numberOfSections(in tableView: UITableView) -> Int { waits ? 2 : 1 }

    private func isStatus(_ section: Int) -> Bool { waits && section == 0 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      isStatus(section) ? 2 : rows.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      // "Sent when the response finishes" is not so while they wait.
      isStatus(section) || waits ? nil : strings.queuedDraftsSessionNote
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
      cell.accessoryView = nil
      cell.accessibilityCustomActions = nil
      cell.selectionStyle = .none
      if isStatus(indexPath.section) {
        statusCell(cell, row: indexPath.row)
        return cell
      }
      switch rows[indexPath.row] {
      case .draft(let draft): draftCell(cell, draft)
      case .removed(let draft): removedCell(cell, draft)
      }
      return cell
    }

    /// Why the queue waits (the send's own words for a refused batch), then
    /// Send or Try Again.
    private func statusCell(_ cell: UITableViewCell, row: Int) {
      var content = UIListContentConfiguration.subtitleCell()
      if row == 0 {
        content.text = state.admissionFailed ? strings.queuedDraftsSendFailed : strings.queuedDraftsHeldAfterFailure
        content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
        content.textProperties.color = state.admissionFailed ? .systemRed : .secondaryLabel
        content.secondaryText =
          state.admissionFailed
          ? TranscriptWords(strings).queueRefusal(args: state.refusalArgs, text: state.refusal) : nil
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 0
      } else {
        content.text = state.admissionFailed ? strings.retry : strings.send
        content.textProperties.color = queue.isBusy("retry") ? .secondaryLabel : .tintColor
        cell.selectionStyle = .default
        cell.accessibilityTraits = .button
      }
      cell.contentConfiguration = content
    }

    private func draftCell(_ cell: UITableViewCell, _ draft: QueuedDraftDto) {
      let frozen = draft.frozen || state.phase != .idle
      var content = UIListContentConfiguration.subtitleCell()
      content.text = draft.text.isEmpty ? nil : draft.text
      content.textProperties.numberOfLines = 4
      content.textProperties.color = frozen ? .secondaryLabel : .label
      content.secondaryAttributedText = files(draft)
      content.secondaryTextProperties.numberOfLines = 0
      cell.contentConfiguration = content
      cell.accessibilityLabel = draft.text.isEmpty ? nil : draft.text
      cell.accessibilityValue = content.secondaryAttributedText?.string
      guard !frozen, !queue.isBusy(draft.id) else { return }
      cell.selectionStyle = .default
      let more = UIButton(type: .system)
      more.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
      more.accessibilityLabel = strings.more
      more.menu = menu(draft)
      more.showsMenuAsPrimaryAction = true
      more.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
      cell.accessoryView = more
      cell.accessibilityCustomActions = actions(draft).map { action in
        UIAccessibilityCustomAction(name: action.title) { _ in
          action.run()
          return true
        }
      }
    }

    /// Each file's name, with where its upload is, and what holds the
    /// message.
    private func files(_ draft: QueuedDraftDto) -> NSAttributedString? {
      var lines: [NSAttributedString] = draft.attachments.map { file in
        let name = file.name ?? strings.fileRemoved
        switch file.status {
        case .failed:
          let failed = NSMutableAttributedString(
            attachment: NSTextAttachment(image: UIImage(systemName: "exclamationmark.circle") ?? UIImage()))
          failed.append(NSAttributedString(string: " \(name)"))
          failed.addAttribute(.foregroundColor, value: UIColor.systemRed, range: NSRange(location: 0, length: failed.length))
          return failed
        case .uploading:
          return NSAttributedString(string: "\(name) · \(strings.nativeChatPageAttachmentUploading)")
        default:
          return NSAttributedString(string: name)
        }
      }
      lines += draft.context.map { NSAttributedString(string: $0.name) }
      switch draft.readiness {
      case .uploading: lines.append(NSAttributedString(string: strings.queuedDraftUploading))
      case .failed:
        lines.append(
          NSAttributedString(string: strings.queuedDraftFileFailed, attributes: [.foregroundColor: UIColor.systemRed]))
      default: break
      }
      guard !lines.isEmpty else { return nil }
      let text = NSMutableAttributedString()
      for (index, line) in lines.enumerated() {
        if index > 0 { text.append(NSAttributedString(string: "\n")) }
        text.append(line)
      }
      return text
    }

    private func removedCell(_ cell: UITableViewCell, _ draft: QueuedDraftDto) {
      var content = UIListContentConfiguration.cell()
      content.text = strings.queuedDraftRemoved
      content.textProperties.color = .secondaryLabel
      cell.contentConfiguration = content
      let undo = UIButton(configuration: .plain())
      undo.configuration?.title = strings.queuedDraftUndo
      undo.addAction(UIAction { [weak self] _ in self?.undo(draft.id) }, for: .primaryActionTriggered)
      undo.sizeToFit()
      // Its restore is out: Undo waits for the answer.
      let restoring = queue.isBusy(draft.id)
      undo.isEnabled = !restoring
      cell.accessoryView = undo
      cell.accessibilityLabel = strings.queuedDraftRemoved
      cell.accessibilityCustomActions =
        restoring
        ? nil
        : [
          UIAccessibilityCustomAction(name: strings.queuedDraftUndo) { [weak self] _ in
            self?.undo(draft.id)
            return true
          }
        ]
    }

    // MARK: Actions

    private struct Action {
      var title: String
      var image: String
      var destructive = false
      var run: () -> Void
    }

    /// Edit, Stop & Send (only where the core offers it, and once its files
    /// are uploaded), Remove File for each file, then Delete.
    private func actions(_ draft: QueuedDraftDto) -> [Action] {
      var actions = [Action(title: strings.edit, image: "pencil") { [weak self] in self?.edit(draft) }]
      if state.sendNowOffered, draft.readiness == .ready {
        actions.append(
          Action(title: strings.queuedDraftSendNow, image: "arrow.up.circle") { [weak self] in
            self?.sendNow(draft.id)
          })
      }
      for file in draft.attachments {
        actions.append(
          Action(title: "\(strings.removeFile): \(file.name ?? strings.fileRemoved)", image: "paperclip") {
            [weak self] in self?.run(draft.id) { await $0.removeFile(draft.id, key: file.key) }
          })
      }
      actions.append(
        Action(title: strings.delete, image: "trash", destructive: true) { [weak self] in
          self?.run(draft.id) { await $0.remove(draft) }
        })
      return actions
    }

    private func menu(_ draft: QueuedDraftDto) -> UIMenu {
      UIMenu(
        children: actions(draft).map { action in
          UIAction(
            title: action.title, image: UIImage(systemName: action.image),
            attributes: action.destructive ? .destructive : []
          ) { _ in action.run() }
        })
    }

    private func draft(at indexPath: IndexPath) -> QueuedDraftDto? {
      guard !isStatus(indexPath.section), indexPath.row < rows.count, case .draft(let draft) = rows[indexPath.row],
        !draft.frozen, state.phase == .idle, !queue.isBusy(draft.id)
      else { return nil }
      return draft
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      if isStatus(indexPath.section) {
        if indexPath.row == 1 { retry(nil) }
        return
      }
      if let draft = draft(at: indexPath) { edit(draft) }
    }

    override func tableView(
      _ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
      guard let draft = draft(at: indexPath) else { return nil }
      let delete = UIContextualAction(style: .destructive, title: strings.delete) { [weak self] _, _, done in
        self?.run(draft.id) { await $0.remove(draft) }
        done(true)
      }
      return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(
      _ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
      guard let draft = draft(at: indexPath), state.sendNowOffered, draft.readiness == .ready else { return nil }
      let now = UIContextualAction(style: .normal, title: strings.queuedDraftSendNow) { [weak self] _, _, done in
        self?.sendNow(draft.id)
        done(true)
      }
      now.backgroundColor = .systemBlue
      return UISwipeActionsConfiguration(actions: [now])
    }

    override func tableView(
      _ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let draft = draft(at: indexPath) else { return nil }
      return UIContextMenuConfiguration(actionProvider: { [weak self] _ in self?.menu(draft) })
    }

    /// Runs a call; a refusal the person should hear of is said.
    private func run(_ key: String, _ call: @escaping (ChatQueueModel) async -> ChatQueueModel.Outcome) {
      Task { [weak self, queue] in
        let outcome = await call(queue)
        guard let self, outcome.isFailure else { return }
        self.say(outcome.refusal?.words(self.strings) ?? self.strings.errorMessage)
      }
    }

    private func undo(_ draftId: String) {
      // Refused (its time was up at the services) is said too: the page
      // still offered it.
      Task { [weak self, queue] in
        let outcome = await queue.restore(draftId)
        guard let self, outcome.isFailure || outcome == .conflict else { return }
        self.say(outcome.refusal?.words(self.strings) ?? self.strings.errorMessage)
      }
    }

    private func sendNow(_ draftId: String) {
      Task { [weak self, queue] in
        let outcome = await queue.sendNow(draftId)
        guard let self else { return }
        switch outcome {
        case .admitted: self.dismiss(animated: true)
        case .waitingForUpload: self.say(self.strings.queuedDraftUploading)
        case .stopFailed: self.say(self.strings.queuedDraftStopFailed)
        case .sendFailed where queue.state?.refusalArgs.flatMap(EarlierMessages.init(args:)) != nil:
          self.retry(draftId)
        case .sendFailed: self.say(self.strings.queuedDraftsSendFailed)
        case .failed: self.say(self.strings.errorMessage)
        case .refused(let refusal): self.say(refusal.words(self.strings))
        case .nothing, .ignored: break
        }
      }
    }

    private func edit(_ draft: QueuedDraftDto) {
      let editor = QueueEditController(text: draft.text, strings: strings) { [weak self, queue] text, done in
        Task {
          let outcome = await queue.edit(draft.id, text: text)
          done(!outcome.isFailure)
          guard let self else { return }
          switch outcome {
          case .done, .ask, .ignored: break
          // It started sending meanwhile: the editor closes, and says why.
          case .conflict: self.say(self.strings.queuedDraftsSending)
          case .failed, .cannotGoOn: self.say(self.strings.errorMessage)
          case .refused(let refusal): self.say(refusal.words(self.strings))
          }
        }
      }
      let sheet = UINavigationController(rootViewController: editor)
      sheet.overrideUserInterfaceStyle = navigationController?.overrideUserInterfaceStyle ?? .unspecified
      if let presentation = sheet.sheetPresentationController {
        presentation.detents = [.medium()]
        presentation.prefersGrabberVisible = true
      }
      present(sheet, animated: true)
    }
  }

  /// The sheet's Hermes mode: the turns a Hermes Desktop Gateway queued, as
  /// it lists them, with Edit where it takes new words and Delete. No Send
  /// Now, Undo or files: the gateway has no "run this now", a cancelled turn
  /// cannot be put back, and these turns carry words only.
  private final class HermesQueueList: UITableViewController, QueueListing {
    private let queue: HermesQueueModel
    private let strings: ConduitStrings
    private let say: (String) -> Void
    private let giveBack: (String) -> Bool
    private var rows: [HermesQueuedTurnDto] = []
    private var busy: Set<String> = []
    /// The turn being edited, as listed when Edit was tapped: kept in the
    /// list if it leaves the queue meanwhile, so Save asks Hermes (which
    /// says why) and the words are not lost.
    private var editedTurn: HermesQueuedTurnDto?
    private weak var editor: QueueEditController?
    /// The sheet was to close while an edit was open: it closes once the
    /// editor goes.
    private var closeAfterEdit = false

    init(
      queue: HermesQueueModel, strings: ConduitStrings, say: @escaping (String) -> Void,
      giveBack: @escaping (String) -> Bool
    ) {
      self.queue = queue
      self.strings = strings
      self.say = say
      self.giveBack = giveBack
      super.init(style: .insetGrouped)
      title = strings.queuedDraftsTitle
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
      _ = show()
    }

    /// The page closed the sheet (another connection, chat or account, or
    /// nothing left): words being edited go back to an empty message box. A
    /// save still out gives them back itself once answered.
    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      guard navigationController?.isBeingDismissed == true, let editor, editedTurn != nil, !editor.saving else { return }
      let words = editor.words
      editedTurn = nil
      if !words.isEmpty { _ = giveBack(words) }
    }

    /// Another connection, or no queue to show: an edit's words go to an
    /// empty message box of their chat; with the box full, the editor stays
    /// with them, to copy, and the sheet closes once it goes. A save still
    /// out keeps it too: its answer says where the words go.
    func closing() -> Bool {
      guard editedTurn != nil, let editor else { return false }
      if !editor.saving {
        let words = editor.words
        guard !words.isEmpty, !giveBack(words) else {
          editedTurn = nil
          return false
        }
        editor.copyInstead()
        editor.say(nil)
      }
      closeAfterEdit = true
      return true
    }

    func show() -> Bool {
      guard queue.work != nil else { return false }
      var shown = queue.turns
      if let editedTurn, !shown.contains(where: { $0.id == editedTurn.id }) { shown.append(editedTurn) }
      guard !shown.isEmpty else { return false }
      let changed = shown != rows || queue.busyKeys != busy
      rows = shown
      busy = queue.busyKeys
      if changed, isViewLoaded { tableView.reloadData() }
      return true
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      // The gateway queues an edit last, under a new id.
      rows.contains(where: \.editable) ? strings.hermesQueueEditMovesLast : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
      let turn = rows[indexPath.row]
      let out = queue.isBusy(turn.id) || editedTurn?.id == turn.id
      var content = UIListContentConfiguration.cell()
      content.text = turn.text
      content.textProperties.numberOfLines = 4
      content.textProperties.color = out ? .secondaryLabel : .label
      cell.contentConfiguration = content
      cell.accessibilityLabel = turn.text
      cell.accessoryView = nil
      cell.accessibilityCustomActions = nil
      cell.selectionStyle = .none
      guard !out else { return cell }
      cell.selectionStyle = turn.editable ? .default : .none
      let more = UIButton(type: .system)
      more.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
      more.accessibilityLabel = strings.more
      more.menu = menu(turn)
      more.showsMenuAsPrimaryAction = true
      more.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
      cell.accessoryView = more
      cell.accessibilityCustomActions = actions(turn).map { action in
        UIAccessibilityCustomAction(name: action.title) { _ in
          action.run()
          return true
        }
      }
      return cell
    }

    private struct Action {
      var title: String
      var image: String
      var destructive = false
      var run: () -> Void
    }

    /// Edit where the gateway takes new words, then Delete.
    private func actions(_ turn: HermesQueuedTurnDto) -> [Action] {
      var actions: [Action] = []
      if turn.editable {
        actions.append(Action(title: strings.edit, image: "pencil") { [weak self] in self?.edit(turn) })
      }
      actions.append(
        Action(title: strings.delete, image: "trash", destructive: true) { [weak self] in self?.remove(turn) })
      return actions
    }

    private func menu(_ turn: HermesQueuedTurnDto) -> UIMenu {
      UIMenu(
        children: actions(turn).map { action in
          UIAction(
            title: action.title, image: UIImage(systemName: action.image),
            attributes: action.destructive ? .destructive : []
          ) { _ in action.run() }
        })
    }

    private func turn(at indexPath: IndexPath) -> HermesQueuedTurnDto? {
      guard indexPath.row < rows.count else { return nil }
      let turn = rows[indexPath.row]
      return queue.isBusy(turn.id) || editedTurn != nil ? nil : turn
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      if let turn = turn(at: indexPath), turn.editable { edit(turn) }
    }

    override func tableView(
      _ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
      guard let turn = turn(at: indexPath) else { return nil }
      let delete = UIContextualAction(style: .destructive, title: strings.delete) { [weak self] _, _, done in
        self?.remove(turn)
        done(true)
      }
      return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(
      _ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let turn = turn(at: indexPath) else { return nil }
      return UIContextMenuConfiguration(actionProvider: { [weak self] _ in self?.menu(turn) })
    }

    private func remove(_ turn: HermesQueuedTurnDto) {
      Task { [queue, strings, say] in
        let outcome = await queue.remove(turn.id)
        let notice: String? =
          switch outcome {
          case .done, .ignored: nil
          case .started: strings.hermesQueueRemoveStarted
          case .gone: strings.hermesQueueRemoveGone
          case .unknown, .unsupported: strings.hermesQueueRemoveUnknown
          case .failed: strings.errorMessage
          case .refused(let refusal): refusal.words(strings)
          }
        if let notice { say(notice) }
      }
    }

    private func edit(_ turn: HermesQueuedTurnDto) {
      guard editedTurn == nil else { return }
      editedTurn = turn
      tableView.reloadData()
      let editor = QueueEditController(text: turn.text, strings: strings) { [weak self] text, done in
        self?.save(turn, text: text, done: done)
      }
      editor.onClose = { [weak self] in
        guard let self, self.editedTurn?.id == turn.id else { return }
        self.editedTurn = nil
        if self.closeAfterEdit || !self.show() { (self.navigationController as? ChatQueueSheet)?.close() }
        self.tableView.reloadData()
      }
      self.editor = editor
      let sheet = UINavigationController(rootViewController: editor)
      sheet.overrideUserInterfaceStyle = navigationController?.overrideUserInterfaceStyle ?? .unspecified
      if let presentation = sheet.sheetPresentationController {
        presentation.detents = [.medium()]
        presentation.prefersGrabberVisible = true
      }
      present(sheet, animated: true)
    }

    /// Saves the edit. Not used (the turn started, went, or the gateway won't
    /// change it): the words go to an empty message box, and the sheet makes
    /// way; with words already in the box, the editor keeps them, to copy.
    /// Not answered: the editor stays, to save again under the same edit.
    private func save(_ turn: HermesQueuedTurnDto, text: String, done: @escaping (Bool) -> Void) {
      let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
      // The editor that saved: the answer is its own, whatever shows then.
      Task { [weak self, weak editor = self.editor, queue, strings, say, giveBack] in
        let outcome = await queue.edit(turn.id, text: words)
        switch outcome {
        case .done:
          done(true)
        case .unknown:
          done(false)
          editor?.say(strings.hermesQueueEditUnknown)
        case .started, .gone, .unsupported:
          let (notice, copyNotice) =
            switch outcome {
            case .started: (strings.hermesQueueEditStarted, strings.hermesQueueEditStartedCopy)
            case .gone: (strings.hermesQueueEditGone, strings.hermesQueueEditGoneCopy)
            default: (strings.hermesQueueEditUnsupported, strings.hermesQueueEditUnsupportedCopy)
            }
          if giveBack(words) {
            if self?.editedTurn?.id == turn.id { self?.editedTurn = nil }
            done(true)
            (self?.navigationController as? ChatQueueSheet)?.close()
            say(notice)
          } else if let editor {
            done(false)
            editor.copyInstead()
            // The box holds other words: these stay here, to copy.
            editor.say(copyNotice)
          }
        case .failed:
          done(false)
          say(strings.errorMessage)
        case .refused(let refusal):
          done(false)
          say(refusal.words(strings))
        case .ignored:
          // Another connection, chat or account: the words go back to an
          // empty box of the chat they came from, or stay here, to copy.
          if giveBack(words) || editor == nil {
            done(true)
          } else {
            done(false)
            editor?.copyInstead()
          }
        }
      }
    }
  }

  /// A queued message's words, edited: Cancel and Save, Save off while empty.
  /// Above the words, a note when the last save needs saying again; Save
  /// becomes Copy once the words can no longer be saved here.
  private final class QueueEditController: UIViewController, UITextViewDelegate {
    private let field = UITextView()
    private let note = UILabel()
    /// Saves the words; told whether the editor closes (else Save comes
    /// back).
    private let save: (String, @escaping (Bool) -> Void) -> Void
    private let strings: ConduitStrings
    /// It went, however it was closed.
    var onClose: (() -> Void)?
    private var closed = false
    /// The words as they stand.
    var words: String { field.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(text: String, strings: ConduitStrings, save: @escaping (String, @escaping (Bool) -> Void) -> Void) {
      self.save = save
      self.strings = strings
      super.init(nibName: nil, bundle: nil)
      field.text = text
      title = strings.edit
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      field.font = .preferredFont(forTextStyle: .body)
      field.adjustsFontForContentSizeCategory = true
      field.accessibilityLabel = strings.edit
      field.delegate = self
      note.font = .preferredFont(forTextStyle: .footnote)
      note.adjustsFontForContentSizeCategory = true
      note.textColor = .secondaryLabel
      note.numberOfLines = 0
      note.isHidden = true
      let stack = UIStackView(arrangedSubviews: [note, field])
      stack.axis = .vertical
      stack.spacing = 8
      stack.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8),
      ])
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.save, primaryAction: UIAction { [weak self] _ in self?.saveTapped() })
      navigationItem.rightBarButtonItem?.style = .done
      textViewDidChange(field)
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      field.becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard !closed, navigationController?.presentingViewController == nil || isBeingDismissed else { return }
      closed = true
      onClose?()
    }

    /// Shows `text` above the words (none: nothing), and says it.
    func say(_ text: String?) {
      note.text = text
      note.isHidden = text == nil
      if let text { UIAccessibility.post(notification: .announcement, argument: text) }
    }

    /// The words can no longer be saved here: Save becomes Copy, which takes
    /// them to the clipboard and closes.
    func copyInstead() {
      field.isEditable = false
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.copy,
        primaryAction: UIAction { [weak self] _ in
          guard let self else { return }
          UIPasteboard.general.string = self.field.text
          self.dismiss(animated: true)
        })
    }

    /// A save is out: the words it took are the words saved, so nothing is
    /// typed or saved again until it answers.
    private(set) var saving = false

    func textViewDidChange(_ textView: UITextView) {
      navigationItem.rightBarButtonItem?.isEnabled =
        !saving && !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveTapped() {
      guard !saving else { return }
      saving = true
      field.isEditable = false
      textViewDidChange(field)
      // The editor stays until its save answers: the answer is about it.
      navigationController?.isModalInPresentation = true
      navigationItem.leftBarButtonItem?.isEnabled = false
      save(field.text) { [weak self] closes in
        guard let self else { return }
        self.saving = false
        self.navigationController?.isModalInPresentation = false
        self.navigationItem.leftBarButtonItem?.isEnabled = true
        if closes {
          self.dismiss(animated: true)
        } else {
          self.field.isEditable = true
          self.textViewDidChange(self.field)
        }
      }
    }
  }

  extension UIFont {
    /// This text style's font, semibold, following the text size.
    fileprivate func semibold() -> UIFont {
      fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
  }
#endif
