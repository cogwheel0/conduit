#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// Chat Settings over the native page: the editor (system prompt and
  /// parameters, Save and Cancel), or with Advanced off what applies, drawn
  /// from `ChatSettingsModel`. While a save is out the form takes no edits
  /// and the sheet cannot be dismissed; edits are not dropped unasked.
  final class ChatSettingsSheet: UINavigationController, UIAdaptivePresentationControllerDelegate {
    let model: ChatSettingsModel
    private let strings: ConduitStrings
    private let form: ChatSettingsFormController

    init(model: ChatSettingsModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      form = ChatSettingsFormController(model: model, strings: strings)
      super.init(rootViewController: form)
      modalPresentationStyle = .pageSheet
      if let sheet = sheetPresentationController {
        sheet.detents = [.medium(), .large()]
        sheet.prefersGrabberVisible = true
      }
      model.onChange = { [weak self] in self?.changed() }
      model.onOwnerGone = { [weak self] in self?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      presentationController?.delegate = self
      Task { await model.load() }
    }

    private func changed() {
      isModalInPresentation = model.dirty || model.saving
      form.show()
    }

    func close() {
      presentingViewController?.dismiss(animated: true)
    }

    /// Typing wants the room the keyboard leaves.
    func expand() {
      guard let sheet = sheetPresentationController, sheet.selectedDetentIdentifier != .large else { return }
      sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }

    /// Asks before edits are dropped; `then` runs when they may be. Nothing
    /// goes while a save is out.
    func confirmDiscard(_ then: @escaping () -> Void) {
      guard !model.saving else { return }
      guard model.dirty else { return then() }
      let alert = UIAlertController(
        title: strings.workspaceEditorDiscardTitle, message: strings.workspaceEditorDiscardMessage,
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.workspaceEditorKeepEditing, style: .cancel))
      alert.addAction(
        UIAlertAction(title: strings.workspaceEditorDiscardConfirm, style: .destructive) { _ in then() })
      (topViewController ?? self).present(alert, animated: true)
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
      confirmDiscard { [weak self] in self?.close() }
    }
  }

  private final class ChatSettingsFormController: UITableViewController, UITextViewDelegate, UITextFieldDelegate {
    private enum Section: Equatable {
      case system, parameters, reset, applied, advanced
    }

    /// What the table's rows are built from: typing changes none of it, so
    /// a field keeps its keyboard while the form is checked.
    private struct Layout: Equatable {
      var phase: ChatSettingsModel.Phase
      var sections: [Section]
      var systemCustom: Bool
      var keys: [String]
      var applied: [ChatSettingApplied]
    }

    private let model: ChatSettingsModel
    private let strings: ConduitStrings
    private var layout: Layout?
    private var sections: [Section] = []
    private var parameterCells: [String: ChatSettingCell] = [:]
    private lazy var systemCell = ChatSettingCell(key: "system", choice: true)
    private lazy var promptCell = SystemPromptCell(strings: strings, delegate: self)
    private let header = UIStackView()
    private let failureLabel = UILabel()
    private let descriptionLabel = UILabel()

    init(model: ChatSettingsModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var sheet: ChatSettingsSheet? { navigationController as? ChatSettingsSheet }

    override func viewDidLoad() {
      super.viewDidLoad()
      tableView.keyboardDismissMode = .interactive
      for label in [failureLabel, descriptionLabel] {
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
      }
      failureLabel.textColor = .systemRed
      descriptionLabel.textColor = .secondaryLabel
      header.axis = .vertical
      header.spacing = 8
      header.addArrangedSubview(failureLabel)
      header.addArrangedSubview(descriptionLabel)
      show()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      sizeHeader()
    }

    // MARK: Showing

    func show() {
      guard isViewLoaded else { return }
      let state = model.state
      let ready = model.phase == .ready && state != nil
      title = ready && !model.editing ? strings.chatSettingsApplied : strings.chatSettingsTitle
      showBar()
      var sections: [Section] = []
      if ready, let state {
        if model.editing {
          sections = [.system, .parameters] + (model.canEdit ? [.reset] : [])
        } else {
          sections = [.applied] + (!state.advanced && model.canEdit ? [.advanced] : [])
        }
      }
      let next = Layout(
        phase: model.phase, sections: sections, systemCustom: model.edit("system")?.mode == .custom,
        keys: state?.parameters.map(\.key) ?? [], applied: state?.applied ?? [])
      if next != layout {
        if next.keys != layout?.keys || next.phase != layout?.phase { parameterCells = [:] }
        layout = next
        self.sections = sections
        tableView.backgroundView = backdrop()
        tableView.reloadData()
      }
      refresh()
      // While saving the form takes no edits.
      tableView.isUserInteractionEnabled = !model.saving
    }

    private lazy var saveItem = UIBarButtonItem(
      title: strings.save, style: .done, target: self, action: #selector(saveTapped))
    private lazy var savingItem: UIBarButtonItem = {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.startAnimating()
      return UIBarButtonItem(customView: spinner)
    }()
    private lazy var cancelItem = UIBarButtonItem(
      systemItem: .cancel,
      primaryAction: UIAction { [weak self] _ in self?.sheet?.confirmDiscard { self?.sheet?.close() } })
    private lazy var doneItem = UIBarButtonItem(
      systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.sheet?.close() })

    private func showBar() {
      if model.phase == .ready, model.editing {
        navigationItem.leftBarButtonItem = cancelItem
        let item = model.saving ? savingItem : saveItem
        if navigationItem.rightBarButtonItem !== item { navigationItem.rightBarButtonItem = item }
        saveItem.isEnabled = model.canSave
        cancelItem.isEnabled = !model.saving
      } else {
        navigationItem.leftBarButtonItem = nil
        navigationItem.rightBarButtonItem = doneItem
      }
    }

    /// What changes as the person edits, in place: each field's value,
    /// choice and verdict, the failure line, Reset All.
    private func refresh() {
      var resized = false
      if let state = model.state {
        for field in state.parameters {
          guard let cell = parameterCells[field.key], let edit = model.edit(field.key) else { continue }
          resized = cell.show(field, edit, error: model.errors[field.key], strings: strings) || resized
          cell.onEdit = { [weak self] mode, text in self?.model.set(field.key, mode: mode, text: text) }
        }
        if let edit = model.edit("system") {
          systemCell.showSystem(edit, strings: strings) { [weak self] mode in
            self?.model.set("system", mode: mode, text: mode == .custom ? self?.promptCell.text ?? "" : "")
          }
          resized = promptCell.show(edit, error: model.errors["system"].map { error in
            ChatSettingsWords.error(error, state.systemPrompt, strings)
          }) || resized
        }
      }
      for section in [Section.reset, .advanced] {
        if let row = sections.firstIndex(of: section),
          let cell = tableView.cellForRow(at: IndexPath(row: 0, section: row))
        {
          showEnabled(cell, section)
        }
      }
      let failure = model.failure?.words(strings)
      if failureLabel.text != failure {
        failureLabel.text = failure
        failureLabel.isHidden = failure == nil
        if let failure { UIAccessibility.post(notification: .announcement, argument: failure) }
        resized = true
      }
      let description =
        model.phase != .ready ? nil
        : model.editing ? strings.chatSettingsDescription : strings.chatSettingsAppliedDescription
      if descriptionLabel.text != description {
        descriptionLabel.text = description
        resized = true
      }
      if resized {
        sizeHeader()
        UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) }
      }
    }

    private func sizeHeader() {
      let empty = failureLabel.text == nil && descriptionLabel.text == nil
      guard !empty else {
        if tableView.tableHeaderView != nil { tableView.tableHeaderView = nil }
        return
      }
      descriptionLabel.isHidden = descriptionLabel.text == nil
      failureLabel.isHidden = failureLabel.text == nil
      let margins = tableView.layoutMargins
      let width = tableView.bounds.width - margins.left - margins.right
      let size = header.systemLayoutSizeFitting(
        CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel)
      let holder = tableView.tableHeaderView ?? UIView()
      let frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: size.height + 16)
      guard holder.frame != frame || header.superview !== holder else { return }
      holder.frame = frame
      header.frame = CGRect(x: margins.left, y: 8, width: width, height: size.height)
      if header.superview !== holder { holder.addSubview(header) }
      tableView.tableHeaderView = holder
    }

    /// Loading, or why there is no form.
    private func backdrop() -> UIView? {
      switch model.phase {
      case .ready: return nil
      case .loading:
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()
        return spinner
      case .loadFailed:
        let message = model.loadRefusal?.words(strings) ?? strings.errorMessage
        return SheetMessageView(message: message, action: strings.retry) { [weak self] in
          guard let model = self?.model else { return }
          Task { await model.load() }
        }
      }
    }

    @objc private func saveTapped() {
      view.endEditing(true)
      Task {
        guard await model.save() == .saved else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: strings.saved)
        sheet?.close()
      }
    }

    // MARK: Rows

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      guard let state = model.state else { return 0 }
      switch sections[section] {
      case .system: return state.canEditSystemPrompt && layout?.systemCustom == true ? 2 : 1
      case .parameters: return state.canEditParameters ? state.parameters.count : 1
      case .reset, .advanced: return 1
      case .applied: return state.applied.count
      }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      sections[section] == .parameters ? strings.chatSettingsParameters : nil
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      sections[section] == .parameters && model.state?.otherKept == true ? strings.chatSettingsOtherKept : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      guard let state = model.state else { return UITableViewCell() }
      switch sections[indexPath.section] {
      case .system:
        guard state.canEditSystemPrompt else { return note(strings.chatSettingsSystemPromptLocked) }
        return indexPath.row == 0 ? systemCell : promptCell
      case .parameters:
        guard state.canEditParameters else { return note(strings.chatSettingsParametersLocked) }
        let field = state.parameters[indexPath.row]
        let cell =
          parameterCells[field.key] ?? ChatSettingCell(key: field.key, choice: field.kind == .choice, delegate: self)
        parameterCells[field.key] = cell
        if let edit = model.edit(field.key) {
          _ = cell.show(field, edit, error: model.errors[field.key], strings: strings)
        }
        cell.onEdit = { [weak self] mode, text in self?.model.set(field.key, mode: mode, text: text) }
        return cell
      case .reset:
        let cell = action(strings.chatSettingsResetAll)
        showEnabled(cell, .reset)
        return cell
      case .applied:
        let applied = state.applied[indexPath.row]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        content.text = ChatSettingsWords.label(applied.key, strings)
        content.secondaryText = applied.value.map { ChatSettingsWords.choice(applied.key, $0, strings) }
          ?? ChatSettingsWords.modelDefault(applied.key, strings)
        // A prompt reads under its name, whole.
        content.prefersSideBySideTextAndSecondaryText = applied.key != "system"
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        return cell
      case .advanced:
        let cell = action(strings.chatSettingsTurnOnAdvanced)
        showEnabled(cell, .advanced)
        return cell
      }
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
      switch sections[indexPath.section] {
      case .reset: model.canResetAll
      case .advanced: model.canTurnOnAdvanced
      default: false
      }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      switch sections[indexPath.section] {
      case .reset:
        view.endEditing(true)
        model.resetAll()
      case .advanced:
        Task { await model.turnOnAdvanced() }
      default:
        break
      }
    }

    private func note(_ words: String) -> UITableViewCell {
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      var content = cell.defaultContentConfiguration()
      content.text = words
      content.textProperties.color = .secondaryLabel
      cell.contentConfiguration = content
      cell.selectionStyle = .none
      return cell
    }

    private func action(_ title: String) -> UITableViewCell {
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      var content = cell.defaultContentConfiguration()
      content.text = title
      content.textProperties.color = view.tintColor
      cell.contentConfiguration = content
      cell.accessibilityTraits = .button
      return cell
    }

    private func showEnabled(_ cell: UITableViewCell, _ section: Section) {
      let enabled = section == .reset ? model.canResetAll : model.canTurnOnAdvanced
      guard var content = cell.contentConfiguration as? UIListContentConfiguration else { return }
      content.textProperties.color = enabled ? view.tintColor : .tertiaryLabel
      cell.contentConfiguration = content
      cell.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
    }

    // MARK: Typing

    func textViewDidBeginEditing(_ textView: UITextView) { sheet?.expand() }

    func textViewDidChange(_ textView: UITextView) {
      model.set("system", mode: .custom, text: textView.text)
      UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) }
    }

    func textFieldDidBeginEditing(_ textField: UITextField) { sheet?.expand() }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      textField.resignFirstResponder()
      return true
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
        for cell in parameterCells.values { cell.stack(traitCollection) }
        systemCell.stack(traitCollection)
        sizeHeader()
      }
    }
  }

  /// One setting: its name with a text field or a pull-down, Use Your
  /// Default once it holds a value, and under them why the core refuses
  /// what it holds.
  private final class ChatSettingCell: UITableViewCell {
    var onEdit: ((ChatSettingMode, String) -> Void)?
    private let key: String
    private let choice: Bool
    private let name = UILabel()
    private let field = UITextField()
    private let menu = UIButton(configuration: .plain())
    private let reset = UIButton(type: .system)
    private let problem = UILabel()
    private let row = UIStackView()

    init(key: String, choice: Bool, delegate: UITextFieldDelegate? = nil) {
      self.key = key
      self.choice = choice
      super.init(style: .default, reuseIdentifier: nil)
      selectionStyle = .none
      name.font = .preferredFont(forTextStyle: .body)
      name.adjustsFontForContentSizeCategory = true
      name.numberOfLines = 0
      name.isAccessibilityElement = false
      name.setContentHuggingPriority(.required, for: .horizontal)
      problem.font = .preferredFont(forTextStyle: .footnote)
      problem.adjustsFontForContentSizeCategory = true
      problem.textColor = .systemRed
      problem.numberOfLines = 0
      problem.isHidden = true
      let control: UIView
      if choice {
        menu.showsMenuAsPrimaryAction = true
        menu.configuration?.image = UIImage(systemName: "chevron.up.chevron.down")
        menu.configuration?.imagePlacement = .trailing
        menu.configuration?.imagePadding = 4
        menu.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        menu.configuration?.titleLineBreakMode = .byWordWrapping
        menu.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
        menu.contentHorizontalAlignment = .trailing
        menu.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        control = menu
      } else {
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.returnKeyType = .done
        field.delegate = delegate
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        field.addAction(
          UIAction { [weak self] _ in self?.onEdit?(.custom, self?.field.text ?? "") }, for: .editingChanged)
        control = field
      }
      control.setContentHuggingPriority(.defaultLow, for: .horizontal)
      reset.setImage(UIImage(systemName: "arrow.counterclockwise"), for: .normal)
      reset.setContentHuggingPriority(.required, for: .horizontal)
      reset.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      reset.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      reset.isHidden = true
      reset.addAction(
        UIAction { [weak self] _ in
          self?.field.text = ""
          self?.onEdit?(.inherit, "")
        }, for: .primaryActionTriggered)
      for view in [name, control, reset] as [UIView] { row.addArrangedSubview(view) }
      row.spacing = 12
      let column = UIStackView(arrangedSubviews: [row, problem])
      column.axis = .vertical
      column.spacing = 2
      column.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(column)
      let margins = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        column.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        column.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        column.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
        column.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
      ])
      stack(traitCollection)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Side by side, or at the accessibility text sizes the control under
    /// the name, so neither is cut short.
    func stack(_ traits: UITraitCollection) {
      let large = traits.preferredContentSizeCategory.isAccessibilityCategory
      row.axis = large ? .vertical : .horizontal
      row.alignment = large ? .leading : .center
    }

    /// Shows `edit`; true when the refusal line came or went.
    func show(_ field: ChatSettingField, _ edit: ChatSettingFieldEdit, error: ChatSettingError?, strings: ConduitStrings)
      -> Bool
    {
      let label = ChatSettingsWords.label(key, strings)
      name.text = label
      if choice {
        showChoice(field, edit, label: label, strings: strings)
      } else {
        if !self.field.isFirstResponder || edit.mode != .custom {
          self.field.text = edit.mode == .custom ? edit.text : ""
        }
        self.field.placeholder =
          edit.mode == .modelDefault
          ? strings.chatSettingsModelDefault
          : key == "stop" ? strings.chatSettingsStopHint : strings.chatSettingsInherit
        self.field.keyboardType =
          switch field.kind {
          case .decimal, .integer: .numbersAndPunctuation
          default: .default
          }
        self.field.accessibilityLabel = label
        reset.isHidden = edit.mode == .inherit
        reset.accessibilityLabel = "\(strings.chatSettingsUseYourDefault), \(label)"
      }
      let words = error.map { ChatSettingsWords.error($0, field, strings) }
      let changed = problem.text != words
      problem.text = words
      problem.isHidden = words == nil
      return changed
    }

    private func showChoice(
      _ field: ChatSettingField, _ edit: ChatSettingFieldEdit, label: String, strings: ConduitStrings
    ) {
      let current: String =
        switch edit.mode {
        case .custom: ChatSettingsWords.choice(key, edit.text, strings)
        case .modelDefault: ChatSettingsWords.modelDefault(key, strings)
        default: strings.chatSettingsInherit
        }
      // A saved value the choices do not offer stays pickable as it is.
      let extra = edit.mode == .custom && !field.choices.contains(edit.text) ? [edit.text] : []
      var actions = [
        UIAction(title: strings.chatSettingsInherit, state: edit.mode == .inherit ? .on : .off) { [weak self] _ in
          self?.onEdit?(.inherit, "")
        },
        UIAction(
          title: ChatSettingsWords.modelDefault(key, strings), state: edit.mode == .modelDefault ? .on : .off
        ) { [weak self] _ in self?.onEdit?(.modelDefault, "") },
      ]
      for value in field.choices + extra {
        actions.append(
          UIAction(
            title: ChatSettingsWords.choice(key, value, strings),
            state: edit.mode == .custom && edit.text == value ? .on : .off
          ) { [weak self] _ in self?.onEdit?(.custom, value) })
      }
      setMenu(current, label: label, actions: actions)
    }

    /// The system prompt's own choice: Your Default, or Custom.
    func showSystem(_ edit: ChatSettingFieldEdit, strings: ConduitStrings, choose: @escaping (ChatSettingMode) -> Void) {
      let custom = edit.mode == .custom
      name.text = strings.chatSettingsSystemPrompt
      setMenu(
        custom ? strings.chatSettingsCustom : strings.chatSettingsInherit, label: strings.chatSettingsSystemPrompt,
        actions: [
          UIAction(title: strings.chatSettingsInherit, state: custom ? .off : .on) { _ in choose(.inherit) },
          UIAction(title: strings.chatSettingsCustom, state: custom ? .on : .off) { _ in choose(.custom) },
        ])
    }

    private func setMenu(_ current: String, label: String, actions: [UIAction]) {
      menu.configuration?.title = current
      menu.menu = UIMenu(children: actions)
      menu.accessibilityLabel = label
      menu.accessibilityValue = current
    }
  }

  /// The custom system prompt: as many lines as it has, with a note under
  /// it when it is empty (no system prompt at all) or why the core refuses
  /// it.
  private final class SystemPromptCell: UITableViewCell {
    private let textView = UITextView()
    private let placeholder = UILabel()
    private let note = UILabel()

    init(strings: ConduitStrings, delegate: UITextViewDelegate) {
      self.strings = strings
      super.init(style: .default, reuseIdentifier: nil)
      selectionStyle = .none
      textView.font = .preferredFont(forTextStyle: .body)
      textView.adjustsFontForContentSizeCategory = true
      textView.isScrollEnabled = false
      textView.backgroundColor = .clear
      textView.textContainerInset = .zero
      textView.textContainer.lineFragmentPadding = 0
      textView.delegate = delegate
      textView.accessibilityLabel = strings.chatSettingsSystemPrompt
      placeholder.text = strings.enterSystemPrompt
      placeholder.font = .preferredFont(forTextStyle: .body)
      placeholder.adjustsFontForContentSizeCategory = true
      placeholder.textColor = .placeholderText
      placeholder.numberOfLines = 0
      placeholder.isAccessibilityElement = false
      note.font = .preferredFont(forTextStyle: .footnote)
      note.adjustsFontForContentSizeCategory = true
      note.numberOfLines = 0
      let column = UIStackView(arrangedSubviews: [textView, note])
      column.axis = .vertical
      column.spacing = 6
      column.translatesAutoresizingMaskIntoConstraints = false
      placeholder.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(column)
      contentView.addSubview(placeholder)
      let margins = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        column.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        column.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        column.topAnchor.constraint(equalTo: margins.topAnchor),
        column.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 88),
        placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
        placeholder.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
        placeholder.topAnchor.constraint(equalTo: textView.topAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private let strings: ConduitStrings

    var text: String { textView.text }

    /// Shows `edit`; true when the note under it came, went or changed.
    func show(_ edit: ChatSettingFieldEdit, error: String?) -> Bool {
      if !textView.isFirstResponder, textView.text != edit.text { textView.text = edit.text }
      placeholder.isHidden = !textView.text.isEmpty
      let words = error ?? (edit.text.isEmpty ? strings.chatSettingsSystemPromptEmptyNote : nil)
      let changed = note.text != words
      note.text = words
      note.textColor = error == nil ? .secondaryLabel : .systemRed
      note.isHidden = words == nil
      return changed
    }
  }
#endif
