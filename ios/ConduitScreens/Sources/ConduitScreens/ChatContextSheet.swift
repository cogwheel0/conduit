#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// Context & Usage over the native page: what `ChatContextModel` read of a
  /// Hermes chat, as grouped rows, and Compact Now where the connection
  /// compacts. Pull to read it again.
  final class ChatContextSheet: UINavigationController {
    let model: ChatContextModel

    init(model: ChatContextModel, strings: ConduitStrings) {
      self.model = model
      let list = ChatContextController(model: model, strings: strings)
      super.init(rootViewController: list)
      modalPresentationStyle = .pageSheet
      if let sheet = sheetPresentationController {
        sheet.detents = [.medium(), .large()]
        sheet.prefersGrabberVisible = true
      }
      model.onChange = { [weak list] in list?.show() }
      model.onOwnerGone = { [weak self] in self?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      Task { await model.load() }
    }

    func close() {
      presentingViewController?.dismiss(animated: true)
    }
  }

  private final class ChatContextController: UITableViewController, UITextFieldDelegate {
    private let model: ChatContextModel
    private let strings: ConduitStrings
    private var sections: [ChatContextRows.Section] = []
    private var compaction = false
    /// Kept across reloads, so what was typed stays.
    private let focus = UITextField()
    private var announced: [String] = []

    init(model: ChatContextModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      super.init(style: .insetGrouped)
      title = strings.hermesContextUsage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        systemItem: .done,
        primaryAction: UIAction { [weak self] _ in (self?.navigationController as? ChatContextSheet)?.close() })
      tableView.keyboardDismissMode = .interactive
      let refresh = UIRefreshControl()
      refresh.addAction(
        UIAction { [weak self, weak refresh] _ in
          guard let model = self?.model else { return }
          Task {
            await model.load()
            refresh?.endRefreshing()
          }
        }, for: .valueChanged)
      refreshControl = refresh
      focus.placeholder = strings.hermesContextCompactFocus
      focus.accessibilityLabel = strings.hermesContextCompactFocus
      focus.font = .preferredFont(forTextStyle: .body)
      focus.adjustsFontForContentSizeCategory = true
      focus.returnKeyType = .done
      focus.clearButtonMode = .whileEditing
      focus.delegate = self
      show()
    }

    func show() {
      guard isViewLoaded else { return }
      sections = model.report.map { ChatContextRows.sections($0, strings) } ?? []
      compaction = model.compactOffered
      tableView.backgroundView = backdrop()
      tableView.reloadData()
      let lines = noteLines.lines
      if lines != announced {
        announced = lines
        if !lines.isEmpty { UIAccessibility.post(notification: .announcement, argument: lines.joined(separator: " ")) }
      }
    }

    private func backdrop() -> UIView? {
      switch model.phase {
      case .ready: return nil
      case .loading:
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()
        return spinner
      case .loadFailed:
        let message = model.loadRefusal?.words(strings) ?? strings.hermesContextLoadFailed
        return SheetMessageView(message: message, action: strings.retry) { [weak self] in
          guard let model = self?.model else { return }
          Task { await model.load() }
        }
      }
    }

    /// Under Compact Now: what it came to, or that a compaction still runs.
    private var noteLines: (lines: [String], failed: Bool) {
      if let note = model.note { return ChatContextRows.note(note, strings) }
      return model.pending ? ([strings.hermesContextCompactPending], false) : ([], false)
    }

    // MARK: Rows

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count + (compaction ? 1 : 0) }

    private func isCompaction(_ section: Int) -> Bool { section == sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      isCompaction(section) ? 2 + noteLines.lines.count : sections[section].rows.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      isCompaction(section) ? strings.hermesContextCompactSection : sections[section].title
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      isCompaction(section) ? strings.hermesContextCompactHint : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      guard isCompaction(indexPath.section) else {
        return ContextRowCell(sections[indexPath.section].rows[indexPath.row], traits: traitCollection)
      }
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      cell.selectionStyle = .none
      switch indexPath.row {
      case 0:
        focus.translatesAutoresizingMaskIntoConstraints = false
        focus.removeFromSuperview()
        cell.contentView.addSubview(focus)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
          focus.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
          focus.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
          focus.topAnchor.constraint(equalTo: margins.topAnchor),
          focus.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
          focus.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
        focus.isEnabled = model.compactEnabled
      case 1:
        var content = cell.defaultContentConfiguration()
        content.text = strings.hermesContextCompactNow
        let enabled = model.compactEnabled
        content.textProperties.color = enabled ? view.tintColor : .tertiaryLabel
        if model.compacting {
          let spinner = UIActivityIndicatorView(style: .medium)
          spinner.startAnimating()
          cell.accessoryView = spinner
        }
        cell.contentConfiguration = content
        cell.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
      default:
        let note = noteLines
        var content = cell.defaultContentConfiguration()
        content.text = note.lines[indexPath.row - 2]
        content.textProperties.font = .preferredFont(forTextStyle: .footnote)
        content.textProperties.color = note.failed ? .systemRed : .secondaryLabel
        cell.contentConfiguration = content
      }
      return cell
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
      isCompaction(indexPath.section) && indexPath.row == 1 && model.compactEnabled
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      guard isCompaction(indexPath.section), indexPath.row == 1 else { return }
      view.endEditing(true)
      let typed = focus.text ?? ""
      Task { [weak self] in
        guard let self else { return }
        // Cleared before the field is back: what is typed during the
        // refresh after it stays.
        await self.model.compact(focus: typed) { [weak self] in self?.focus.text = "" }
      }
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      guard let sheet = navigationController?.sheetPresentationController, sheet.selectedDetentIdentifier != .large
      else { return }
      sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      textField.resignFirstResponder()
      return true
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
        tableView.reloadData()
      }
    }
  }

  /// A figure: its name and value, and a bar under them when it fills
  /// something. One element for VoiceOver.
  private final class ContextRowCell: UITableViewCell {
    init(_ row: ChatContextRows.Row, traits: UITraitCollection) {
      super.init(style: .default, reuseIdentifier: nil)
      selectionStyle = .none
      let name = UILabel()
      name.text = row.label
      name.font = .preferredFont(forTextStyle: .body)
      name.adjustsFontForContentSizeCategory = true
      name.numberOfLines = 0
      let value = UILabel()
      value.text = row.value
      value.font = .preferredFont(forTextStyle: .body)
      value.adjustsFontForContentSizeCategory = true
      value.textColor = .secondaryLabel
      value.numberOfLines = 0
      value.isHidden = row.value.isEmpty
      value.setContentHuggingPriority(.required, for: .horizontal)
      value.setContentCompressionResistancePriority(.required, for: .horizontal)
      let large = traits.preferredContentSizeCategory.isAccessibilityCategory
      let line = UIStackView(arrangedSubviews: [name, value])
      line.axis = large ? .vertical : .horizontal
      line.alignment = large ? .leading : .firstBaseline
      line.spacing = large ? 2 : 12
      let column = UIStackView(arrangedSubviews: [line])
      column.axis = .vertical
      column.spacing = 6
      if let fill = row.fill {
        let bar = UIProgressView(progressViewStyle: .default)
        bar.progress = Float(min(max(fill, 0), 1))
        column.addArrangedSubview(bar)
      }
      column.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(column)
      let margins = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        column.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        column.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        column.topAnchor.constraint(equalTo: margins.topAnchor),
        column.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
      ])
      isAccessibilityElement = true
      accessibilityLabel = row.label
      accessibilityValue = row.value.isEmpty ? nil : row.value
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
  }
#endif
