import ConduitProtocol
import ConduitStrings
import Foundation
import os

/// The page's sheets' log: fixed words only, never a value, a field or a
/// tool's name, a server's address or what an MCP server sent.
let sheetLog = Logger(subsystem: "app.cogwheel.conduit", category: "native-chat-page")

/// A tool, filter or pipe whose personal settings ("valves") the person may
/// set, as the app's composer listed them for the chat.
public struct ToolSettingsTarget: Equatable, Sendable {
  public var kind: ValveTargetKind
  public var id: String
  public var label: String

  public init(kind: ValveTargetKind, id: String, label: String) {
    self.kind = kind
    self.id = id
    self.label = label
  }
}

/// One valve set's form as the person edits it: each field at its server
/// default or with a value of its own, as `valves.get` described it. The
/// typing of what is sent is the core's (`valves.save`); only what the
/// person changed is sent, so a value they left alone is never written.
public struct ValveForm: Equatable, Sendable {
  public let fields: [ValveField]
  public private(set) var values: [ValveEdit]
  private let loaded: [ValveEdit]

  public init(_ fields: [ValveField]) {
    self.fields = fields
    // A field at its default holds what it starts at when made custom.
    loaded = fields.map {
      ValveEdit(key: $0.key, isDefault: $0.isDefault, text: $0.isDefault ? $0.seed : $0.text)
    }
    values = loaded
  }

  public func value(_ key: String) -> ValveEdit? { values.first { $0.key == key } }

  /// What the field's Default/Custom choice says.
  public enum Mode: Equatable, Sendable {
    /// At the server's default.
    case serverDefault
    /// At its default, and the schema declares none.
    case none
    case custom
  }

  public func mode(_ field: ValveField) -> Mode {
    guard value(field.key)?.isDefault ?? field.isDefault else { return .custom }
    return field.hasDefault ? .serverDefault : .none
  }

  public mutating func useDefault(_ key: String, _ useDefault: Bool) {
    guard let index = values.firstIndex(where: { $0.key == key }) else { return }
    values[index].isDefault = useDefault
  }

  /// The person typed, picked or switched: the field has a value of its own.
  public mutating func set(_ key: String, text: String) {
    guard let index = values.firstIndex(where: { $0.key == key }) else { return }
    values[index].isDefault = false
    values[index].text = text
  }

  private static func differs(_ a: ValveEdit, _ b: ValveEdit) -> Bool {
    // A field at its default whose unused text moved is no change.
    a.isDefault != b.isDefault || (!a.isDefault && a.text != b.text)
  }

  public var edited: Bool { zip(values, loaded).contains { Self.differs($0, $1) } }

  /// Why a field's value cannot be saved as it is.
  public enum Problem: Equatable, Sendable { case notANumber, notAWholeNumber }

  /// A custom number that does not read as one. Cleared is not the
  /// default: the app's other forms keep the last number then.
  public func problem(_ key: String) -> Problem? {
    guard let field = fields.first(where: { $0.key == key }), let value = value(key), !value.isDefault
    else { return nil }
    let text = value.text.trimmingCharacters(in: .whitespaces)
    switch field.type {
    case .integer: return Int(text) == nil ? .notAWholeNumber : nil
    case .number: return Double(text) == nil ? .notANumber : nil
    default: return nil
    }
  }

  /// Every field can be saved as it is.
  public var valid: Bool { fields.allSatisfy { problem($0.key) == nil } }

  /// What Save sends: the fields the person changed, in the form's order.
  public var changes: [ValveEdit] {
    zip(values, loaded).filter { Self.differs($0, $1) }.map(\.0)
  }
}

/// Why a save did not go, by the service's reason.
public enum ValveSaveFailure: Equatable, Sendable {
  /// The server did not take the values; its own words when it gave any.
  case invalid(String?)
  case unavailable
  case ownerChanged
  case failed
  /// The server is set to Always use Tailscale, which isn't on.
  case refused(AlwaysRefusal)

  public init(_ error: Error) {
    if let refusal = AlwaysRefusal(error) {
      self = .refused(refusal)
      return
    }
    guard let error = error as? RpcError else {
      self = .failed
      return
    }
    switch error.args["reason"] {
    case "invalid": self = .invalid(error.args["detail"])
    case "unavailable", "denied": self = .unavailable
    case "ownerChanged": self = .ownerChanged
    default: self = .failed
    }
  }

  public func words(_ strings: ConduitStrings) -> String {
    switch self {
    case .invalid(let detail?): return detail
    case .invalid(nil): return strings.personalToolSettingsInvalid
    case .unavailable: return strings.personalToolSettingsUnavailable
    case .ownerChanged: return strings.personalToolSettingsOwnerChanged
    case .failed: return strings.personalToolSettingsSaveFailed
    case .refused(let refusal): return refusal.words(strings)
    }
  }
}

/// The native page's Tool settings: the targets the composer listed, one
/// target's valves loaded, edited and saved over the app's host, for the
/// account in use when it opened.
@MainActor
public final class ToolSettingsModel {
  public enum Phase: Equatable, Sendable {
    case loading
    case ready
    case unavailable
    case loadFailed
    case ownerChanged
  }

  public let targets: [ToolSettingsTarget]
  public private(set) var target: ToolSettingsTarget?
  public private(set) var phase: Phase = .loading
  /// Set with `.loadFailed` when the valves were refused by Always.
  public private(set) var loadRefusal: AlwaysRefusal?
  public var form = ValveForm([]) {
    didSet { onChange?() }
  }
  public private(set) var saving = false
  public private(set) var failure: ValveSaveFailure?

  /// Something it shows changed.
  public var onChange: (() -> Void)?
  /// Another account became the one in use: nothing of this one's may be
  /// shown or saved any more.
  public var onAccountChanged: (() -> Void)?

  private let client: ScreenHostClient
  private var watching: AnyObject?
  private var account: String?
  private var loads = 0

  public init(client: ScreenHostClient, targets: [ToolSettingsTarget]) {
    self.client = client
    self.targets = targets
    target = targets.count == 1 ? targets.first : nil
  }

  /// Notes the account in use and follows it; loads a lone target.
  public func start() async {
    watching = client.watch { [weak self] event in
      guard case .event(_, .success(.accountsChanged(let accounts))) = event else { return }
      self?.accountsChanged(accounts.activeAccountId)
    }
    let requested = loads
    await lookUpAccount()
    // A target opened meanwhile loaded itself.
    if requested == loads, let target { await load(target) }
  }

  /// The account in use, if it can be read and none is noted yet.
  private func lookUpAccount() async {
    let found = try? await client.call(Methods.AccountsList.self).activeAccountId
    if account == nil, !ended { account = found }
  }

  /// Another account, or any change while the one in use is not known:
  /// nothing of this one's may be shown or saved any more.
  private func accountsChanged(_ active: String?) {
    guard !ended, account == nil || active != account else { return }
    ended = true
    account = nil
    loads += 1
    phase = .ownerChanged
    onAccountChanged?()
    onChange?()
  }
  private var ended = false

  /// Opens `target`'s form and loads it.
  public func open(_ target: ToolSettingsTarget) async {
    self.target = target
    await load(target)
  }

  /// Back to the list of targets.
  public func close() {
    loads += 1
    target = nil
    phase = .loading
    saving = false
    failure = nil
    form = ValveForm([])
  }

  public func retry() async {
    guard let target else { return }
    await load(target)
  }

  private func load(_ target: ToolSettingsTarget) async {
    guard !ended else { return }
    loads += 1
    let load = loads
    phase = .loading
    failure = nil
    loadRefusal = nil
    onChange?()
    // Nothing loads for an account not known: Retry looks it up again.
    if account == nil {
      await lookUpAccount()
      guard load == loads, !ended else { return }
      guard account != nil else {
        phase = .loadFailed
        onChange?()
        return
      }
    }
    let document: ValvesDocument?
    var refusal: AlwaysRefusal?
    do {
      document = try await client.call(
        Methods.ValvesGet.self, ValvesRef(kind: target.kind, id: target.id, label: target.label))
    } catch {
      sheetLog.error("tool-settings-load-failed")
      document = nil
      refusal = AlwaysRefusal(error)
    }
    // Another target, or back to the list, meanwhile.
    guard load == loads, phase != .ownerChanged else { return }
    switch document?.phase {
    case .ready?:
      form = ValveForm(document?.fields ?? [])
      phase = .ready
    case .unavailable?: phase = .unavailable
    case .ownerChanged?: phase = .ownerChanged
    default:
      phase = .loadFailed
      loadRefusal = refusal
    }
    onChange?()
  }

  /// Saves what the person changed; true once it is stored.
  public func save() async -> Bool {
    guard let target, phase == .ready, form.edited, form.valid, account != nil, !ended, !saving else {
      return false
    }
    saving = true
    failure = nil
    onChange?()
    let load = loads
    let sent = form.changes
    defer {
      if load == loads {
        saving = false
        onChange?()
      }
    }
    do {
      let document = try await client.call(
        Methods.ValvesSave.self,
        ValvesSave(kind: target.kind, id: target.id, label: target.label, values: sent))
      guard load == loads, phase == .ready else { return false }
      switch document.phase {
      case .ready: return true
      case .ownerChanged: failure = .ownerChanged
      case .unavailable: failure = .unavailable
      default: failure = .failed
      }
    } catch {
      sheetLog.error(
        "tool-settings-save-failed \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      guard load == loads else { return false }
      failure = ValveSaveFailure(error)
    }
    return false
  }
}

#if os(iOS)
  import UIKit

  /// The page's Tool settings sheet: the targets, then one target's form,
  /// drawn natively over the page and presented from it.
  final class ToolSettingsSheet: UINavigationController, UIAdaptivePresentationControllerDelegate {
    private let model: ToolSettingsModel
    private let strings: ConduitStrings
    /// Says what the page should say once the sheet is gone (the account
    /// changed under it).
    var onClosed: ((String?) -> Void)?

    init(model: ToolSettingsModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      let root: UIViewController =
        model.targets.count == 1
        ? ValveFormController(model: model, strings: strings, back: false)
        : ValveTargetsController(model: model, strings: strings)
      super.init(rootViewController: root)
      modalPresentationStyle = .pageSheet
      if let sheet = sheetPresentationController {
        sheet.detents = [.large()]
        sheet.prefersGrabberVisible = true
      }
      model.onAccountChanged = { [weak self] in
        guard let self else { return }
        let words = self.strings.personalToolSettingsOwnerChanged
        self.close(saying: words)
      }
      model.onChange = { [weak self] in self?.changed() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      presentationController?.delegate = self
      Task { await model.start() }
    }

    private func changed() {
      isModalInPresentation = model.form.edited || model.saving
      for case let form as ValveFormController in viewControllers { form.show() }
    }

    func close(saying words: String? = nil) {
      let onClosed = self.onClosed
      self.onClosed = nil
      presentingViewController?.dismiss(animated: true) { onClosed?(words) }
    }

    /// Asks before edits are dropped; `then` runs when they may be.
    func confirmDiscard(_ then: @escaping () -> Void) {
      guard model.form.edited, !model.saving else {
        if !model.saving { then() }
        return
      }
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

  /// The tools, filters and pipe the chat uses that have settings.
  private final class ValveTargetsController: UITableViewController {
    private let model: ToolSettingsModel
    private let strings: ConduitStrings

    init(model: ToolSettingsModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      super.init(style: .insetGrouped)
      title = strings.personalToolSettings
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .close,
        primaryAction: UIAction { [weak self] _ in (self?.navigationController as? ToolSettingsSheet)?.close() })
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      model.targets.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      var content = cell.defaultContentConfiguration()
      content.text = model.targets[indexPath.row].label
      content.image = UIImage(systemName: "slider.horizontal.3")
      cell.contentConfiguration = content
      cell.accessoryType = .disclosureIndicator
      return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      let target = model.targets[indexPath.row]
      navigationController?.pushViewController(
        ValveFormController(model: model, strings: strings, back: true), animated: true)
      Task { await model.open(target) }
    }
  }

  /// One target's valves: each a section with its Default/Custom choice and,
  /// when custom, its control; Save in the bar.
  private final class ValveFormController: UITableViewController, UITextFieldDelegate {
    private let model: ToolSettingsModel
    private let strings: ConduitStrings
    private let back: Bool
    private let failureLabel = UILabel()
    private var shownPhase: ToolSettingsModel.Phase?
    private var shownModes: [ValveForm.Mode] = []
    private var shownProblems: [ValveForm.Problem?] = []

    init(model: ToolSettingsModel, strings: ConduitStrings, back: Bool) {
      self.model = model
      self.strings = strings
      self.back = back
      super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var sheet: ToolSettingsSheet? { navigationController as? ToolSettingsSheet }

    override func viewDidLoad() {
      super.viewDidLoad()
      tableView.keyboardDismissMode = .interactive
      failureLabel.numberOfLines = 0
      failureLabel.font = .preferredFont(forTextStyle: .footnote)
      failureLabel.adjustsFontForContentSizeCategory = true
      failureLabel.textColor = .systemRed
      if back {
        // Back asks before edits go.
        navigationItem.hidesBackButton = true
        navigationItem.leftBarButtonItem = UIBarButtonItem(
          title: strings.back, image: UIImage(systemName: "chevron.backward"),
          primaryAction: UIAction { [weak self] _ in
            self?.sheet?.confirmDiscard {
              self?.model.close()
              self?.navigationController?.popViewController(animated: true)
            }
          })
      } else {
        navigationItem.leftBarButtonItem = UIBarButtonItem(
          systemItem: .cancel,
          primaryAction: UIAction { [weak self] _ in self?.sheet?.confirmDiscard { self?.sheet?.close() } })
      }
      show()
    }

    func show() {
      guard isViewLoaded else { return }
      title = model.target?.label ?? strings.personalToolSettings
      showBar()
      showFailure()
      let problems = model.form.fields.map { model.form.problem($0.key) }
      if model.phase != shownPhase || shownModes != model.form.fields.map(model.form.mode) {
        shownPhase = model.phase
        shownModes = model.form.fields.map(model.form.mode)
        shownProblems = problems
        tableView.backgroundView = backdrop()
        tableView.reloadData()
      } else if problems != shownProblems, model.phase == .ready {
        // Typing: only the footers say so, and the field keeps its keyboard.
        for (section, problem) in problems.enumerated()
        where section < shownProblems.count && problem != shownProblems[section] {
          tableView.footerView(forSection: section)?.textLabel?.text = footer(section)
        }
        shownProblems = problems
        UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) }
      }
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

    private func showBar() {
      let item = model.saving ? savingItem : saveItem
      if navigationItem.rightBarButtonItem !== item { navigationItem.rightBarButtonItem = item }
      saveItem.isEnabled = model.phase == .ready && model.form.edited && model.form.valid
    }

    private func showFailure() {
      let words = model.failure?.words(strings)
      guard failureLabel.text != words else { return }
      failureLabel.text = words
      if let words {
        let size = failureLabel.systemLayoutSizeFitting(
          CGSize(width: tableView.bounds.width - 40, height: 0),
          withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: size.height + 16))
        failureLabel.frame = header.bounds.insetBy(dx: 20, dy: 8)
        failureLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        header.addSubview(failureLabel)
        tableView.tableHeaderView = header
        UIAccessibility.post(notification: .announcement, argument: words)
      } else {
        tableView.tableHeaderView = nil
      }
    }

    /// Loading, or why there is no form.
    private func backdrop() -> UIView? {
      let message: String
      var retry = false
      switch model.phase {
      case .ready:
        guard model.form.fields.isEmpty else { return nil }
        message = strings.workspaceToolValvesEmpty
      case .loading:
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()
        return spinner
      case .unavailable: message = strings.personalToolSettingsUnavailable
      case .ownerChanged: message = strings.personalToolSettingsOwnerChanged
      case .loadFailed:
        message = model.loadRefusal?.words(strings) ?? strings.personalToolSettingsLoadFailed
        retry = true
      }
      return SheetMessageView(
        message: message, action: retry ? strings.retry : nil
      ) { [weak self] in
        guard let self else { return }
        Task { await self.model.retry() }
      }
    }

    @objc private func saveTapped() {
      view.endEditing(true)
      Task {
        guard await model.save() else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: strings.personalToolSettingsSaved)
        sheet?.close()
      }
    }

    // MARK: Rows

    private var fields: [ValveField] { model.phase == .ready ? model.form.fields : [] }

    override func numberOfSections(in tableView: UITableView) -> Int { fields.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      model.form.mode(fields[section]) == .custom ? 2 : 1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      footer(section)
    }

    /// What is wrong with the field's value, then its description.
    private func footer(_ section: Int) -> String? {
      guard section < fields.count else { return nil }
      let field = fields[section]
      let problem: String? =
        switch model.form.problem(field.key) {
        case .notANumber?: strings.chatSettingErrorNotANumber
        case .notAWholeNumber?: strings.chatSettingErrorNotAWholeNumber
        case nil: nil
        }
      let description = field.description?.trimmingCharacters(in: .whitespacesAndNewlines)
      let words = [problem, description?.isEmpty == false ? description : nil].compactMap { $0 }
      return words.isEmpty ? nil : words.joined(separator: "\n")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let field = fields[indexPath.section]
      return indexPath.row == 0 ? modeCell(field) : controlCell(field)
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
      false
    }

    private func label(_ field: ValveField) -> String {
      field.isRequired ? "\(field.title), \(strings.workspaceValveRequired)" : field.title
    }

    private func modeWords(_ mode: ValveForm.Mode) -> String {
      switch mode {
      case .serverDefault: return strings.workspaceValveDefault
      case .none: return strings.workspaceValveNone
      case .custom: return strings.workspaceValveCustom
      }
    }

    /// A row of words and a control: side by side, or at the accessibility
    /// text sizes the control under the words, so neither is cut short.
    private func labelledCell(_ title: String, detail: String? = nil, control: UIView) -> UITableViewCell {
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      let name = UILabel()
      name.text = title
      name.font = .preferredFont(forTextStyle: .body)
      name.adjustsFontForContentSizeCategory = true
      name.numberOfLines = 0
      let words = UIStackView(arrangedSubviews: [name])
      words.axis = .vertical
      words.spacing = 2
      if let detail {
        let small = UILabel()
        small.text = detail
        small.font = .preferredFont(forTextStyle: .footnote)
        small.adjustsFontForContentSizeCategory = true
        small.textColor = .secondaryLabel
        small.numberOfLines = 0
        words.addArrangedSubview(small)
      }
      // The control says the field's name itself.
      words.isAccessibilityElement = false
      words.accessibilityElementsHidden = true
      control.setContentHuggingPriority(.required, for: .horizontal)
      control.setContentCompressionResistancePriority(.required, for: .horizontal)
      let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      let row = UIStackView(arrangedSubviews: [words, control])
      row.axis = large ? .vertical : .horizontal
      row.alignment = large ? .leading : .center
      row.spacing = large ? 6 : 12
      row.translatesAutoresizingMaskIntoConstraints = false
      cell.contentView.addSubview(row)
      let margins = cell.contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        row.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        row.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        row.topAnchor.constraint(equalTo: margins.topAnchor),
        row.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
      ])
      return cell
    }

    /// A pull-down showing `title`, its words wrapping at the largest sizes.
    private func menuButton(_ title: String, menu: UIMenu) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.title = title
      configuration.image = UIImage(systemName: "chevron.up.chevron.down")
      configuration.imagePlacement = .trailing
      configuration.imagePadding = 4
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = UIFont.preferredFont(forTextStyle: .body)
        return attributes
      }
      configuration.titleLineBreakMode = .byWordWrapping
      let button = UIButton(configuration: configuration)
      button.showsMenuAsPrimaryAction = true
      button.menu = menu
      return button
    }

    /// The field's name and its Default/Custom choice.
    private func modeCell(_ field: ValveField) -> UITableViewCell {
      let mode = model.form.mode(field)
      let atDefault: ValveForm.Mode = field.hasDefault ? .serverDefault : .none
      let key = field.key
      let button = menuButton(
        modeWords(mode),
        menu: UIMenu(children: [
          UIAction(title: modeWords(atDefault), state: mode == .custom ? .off : .on) { [weak self] _ in
            self?.model.form.useDefault(key, true)
          },
          UIAction(title: strings.workspaceValveCustom, state: mode == .custom ? .on : .off) { [weak self] _ in
            self?.model.form.useDefault(key, false)
          },
        ]))
      button.accessibilityLabel = label(field)
      button.accessibilityValue = modeWords(mode)
      return labelledCell(
        field.title, detail: field.isRequired ? strings.workspaceValveRequired : nil, control: button)
    }

    /// The custom value's control, by the field's type.
    private func controlCell(_ field: ValveField) -> UITableViewCell {
      let text = model.form.value(field.key)?.text ?? ""
      let key = field.key
      let cell: UITableViewCell
      switch field.type {
      case .boolean:
        let on = text == "true"
        let toggle = UISwitch()
        toggle.isOn = on
        toggle.accessibilityLabel = label(field)
        toggle.addAction(
          UIAction { [weak self, weak toggle] _ in
            self?.model.form.set(key, text: (toggle?.isOn ?? false) ? "true" : "false")
            self?.tableView.reloadRows(at: [IndexPath(row: 1, section: self?.section(key) ?? 0)], with: .none)
          }, for: .valueChanged)
        cell = labelledCell(on ? strings.workspaceValveEnabled : strings.workspaceValveDisabled, control: toggle)
      case .choice:
        let button = menuButton(
          text.isEmpty ? field.title : text,
          menu: UIMenu(
            children: field.options.map { option in
              UIAction(title: option, state: option == text ? .on : .off) { [weak self] _ in
                self?.model.form.set(key, text: option)
                self?.tableView.reloadRows(
                  at: [IndexPath(row: 1, section: self?.section(key) ?? 0)], with: .none)
              }
            }))
        button.contentHorizontalAlignment = .leading
        button.accessibilityLabel = label(field)
        button.accessibilityValue = text
        cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        button.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(button)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
          button.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
          button.trailingAnchor.constraint(lessThanOrEqualTo: margins.trailingAnchor),
          button.topAnchor.constraint(equalTo: margins.topAnchor),
          button.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        ])
      default:
        cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let input: UITextField = field.password ? SecretTextField() : UITextField()
        input.text = text
        input.placeholder = field.title
        input.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true
        input.clearButtonMode = .whileEditing
        input.autocorrectionType = .no
        input.spellCheckingType = .no
        input.autocapitalizationType = .none
        input.isSecureTextEntry = field.password
        // A tool's key is not the account's password: none is offered for it.
        input.textContentType = field.password ? .oneTimeCode : nil
        // Digits with a minus sign: a number valve may be negative, and the
        // field carries no minimum to say otherwise.
        input.keyboardType =
          switch field.type {
          case .integer, .number: .numbersAndPunctuation
          default: .default
          }
        input.returnKeyType = .done
        input.delegate = self
        input.accessibilityLabel = label(field)
        input.addAction(
          UIAction { [weak self, weak input] _ in
            guard let self else { return }
            self.model.form.set(key, text: input?.text ?? "")
          }, for: .editingChanged)
        input.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(input)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
          input.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
          input.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
          input.topAnchor.constraint(equalTo: margins.topAnchor),
          input.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
          input.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
      }
      return cell
    }

    private func section(_ key: String) -> Int {
      fields.firstIndex { $0.key == key } ?? 0
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      textField.resignFirstResponder()
      return true
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      // The rows lay out by the text size: side by side, or stacked.
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
        tableView.reloadData()
      }
    }
  }

  /// A sheet's centred message, with a button under it when there is
  /// something to do.
  final class SheetMessageView: UIView {
    init(message: String, action: String? = nil, run: (() -> Void)? = nil) {
      super.init(frame: .zero)
      let label = UILabel()
      label.text = message
      label.numberOfLines = 0
      label.textAlignment = .center
      label.font = .preferredFont(forTextStyle: .body)
      label.adjustsFontForContentSizeCategory = true
      label.textColor = .secondaryLabel
      let stack = UIStackView(arrangedSubviews: [label])
      stack.axis = .vertical
      stack.alignment = .center
      stack.spacing = 12
      if let action, let run {
        let button = UIButton(configuration: .gray())
        button.configuration?.title = action
        button.addAction(UIAction { _ in run() }, for: .primaryActionTriggered)
        stack.addArrangedSubview(button)
      }
      stack.translatesAutoresizingMaskIntoConstraints = false
      addSubview(stack)
      NSLayoutConstraint.activate([
        stack.centerYAnchor.constraint(equalTo: safeAreaLayoutGuide.centerYAnchor),
        stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor, constant: 16),
        stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor, constant: -16),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
  }
#endif
