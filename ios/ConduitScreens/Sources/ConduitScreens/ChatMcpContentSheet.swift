#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// The page's MCP Content sheet: a server's prompts and resources, a
  /// prompt's arguments, then a preview whose Insert puts the text at the
  /// composer's caret. Presented from the page, over it.
  final class McpContentSheet: UINavigationController {
    let model: McpContentModel
    let strings: ConduitStrings
    /// Puts the text where the person's caret was; nil once it has (the
    /// page closes the sheet), else why not.
    let onInsert: (String) -> String?

    init(model: McpContentModel, strings: ConduitStrings, onInsert: @escaping (String) -> String?) {
      self.model = model
      self.strings = strings
      self.onInsert = onInsert
      super.init(rootViewController: McpInventoryController())
      modalPresentationStyle = .pageSheet
      if let sheet = sheetPresentationController {
        sheet.detents = [.large()]
        sheet.prefersGrabberVisible = true
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      model.onChange = { [weak self] in
        (self?.viewControllers.first as? McpInventoryController)?.show()
      }
      Task { await model.start() }
    }
  }

  /// One server's prompts and resources, with a search, Refresh and, with
  /// more than one server, the server to show in the title's menu.
  private final class McpInventoryController: UITableViewController, UISearchResultsUpdating {
    private var sheet: McpContentSheet? { navigationController as? McpContentSheet }
    private var model: McpContentModel? { sheet?.model }
    private var strings: ConduitStrings { sheet?.strings ?? ConduitStrings(languageTag: nil) }
    private let search = UISearchController(searchResultsController: nil)
    private var prompts: [McpPromptSummary] = []
    private var resources: [McpResourceSummary] = []

    init() { super.init(style: .insetGrouped) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      search.searchResultsUpdater = self
      search.obscuresBackgroundDuringPresentation = false
      search.searchBar.placeholder = strings.directMcpContentSearch
      navigationItem.searchController = search
      navigationItem.hidesSearchBarWhenScrolling = false
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .close,
        primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      let refresh = UIBarButtonItem(
        image: UIImage(systemName: "arrow.clockwise"),
        primaryAction: UIAction { [weak self] _ in
          guard let model = self?.model else { return }
          Task { await model.refresh() }
        })
      refresh.accessibilityLabel = strings.directMcpContentRefresh
      navigationItem.rightBarButtonItem = refresh
      show()
    }

    func updateSearchResults(for searchController: UISearchController) {
      model?.query = searchController.searchBar.text ?? ""
    }

    func show() {
      guard isViewLoaded, let model else { return }
      showTitle(model)
      (prompts, resources) = model.shown
      tableView.backgroundView = backdrop(model)
      navigationItem.rightBarButtonItem?.isEnabled = model.selected != nil
      tableView.reloadData()
    }

    /// The title, or with several servers a menu of them under it.
    private func showTitle(_ model: McpContentModel) {
      title = strings.directMcpContentTitle
      guard case .loaded(let servers) = model.servers, servers.count > 1, let current = model.server else {
        navigationItem.titleView = nil
        return
      }
      let button = UIButton(configuration: .plain())
      button.configuration?.title = current.name
      button.configuration?.image = UIImage(systemName: "chevron.down")
      button.configuration?.imagePlacement = .trailing
      button.configuration?.imagePadding = 4
      button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
        textStyle: .caption1)
      button.configuration?.baseForegroundColor = .label
      button.showsMenuAsPrimaryAction = true
      button.menu = UIMenu(
        title: strings.directMcpContentServer,
        children: servers.map { server in
          UIAction(title: server.name, state: server.id == current.id ? .on : .off) { _ in
            Task { await model.select(server.id) }
          }
        })
      button.accessibilityLabel = strings.directMcpContentServer
      button.accessibilityValue = current.name
      navigationItem.titleView = button
    }

    private func backdrop(_ model: McpContentModel) -> UIView? {
      let spinner = { () -> UIView in
        let view = UIActivityIndicatorView(style: .large)
        view.startAnimating()
        return view
      }
      let failed = model.loadRefusal?.words(strings) ?? strings.directMcpContentLoadFailed
      switch model.servers {
      case .loading: return spinner()
      case .failed:
        return SheetMessageView(message: failed, action: strings.retry) {
          Task { await model.start() }
        }
      case .loaded(let servers) where servers.isEmpty:
        return SheetMessageView(message: strings.directMcpContentEmpty)
      case .loaded:
        break
      }
      switch model.content {
      case .loading: return spinner()
      case .failed:
        return SheetMessageView(message: failed, action: strings.retry) {
          Task { await model.refresh() }
        }
      case .loaded:
        guard prompts.isEmpty, resources.isEmpty else { return nil }
        return SheetMessageView(
          message: model.query.trimmingCharacters(in: .whitespaces).isEmpty
            ? strings.directMcpContentEmpty : strings.directMcpContentNoMatches)
      }
    }

    // MARK: Rows

    private enum Section { case prompts, resources }

    private var sections: [Section] {
      (prompts.isEmpty ? [] : [.prompts]) + (resources.isEmpty ? [] : [.resources])
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
      sections[section] == .prompts ? prompts.count : resources.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      sections[section] == .prompts ? strings.directMcpContentPrompts : strings.directMcpContentResources
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
      var content = cell.defaultContentConfiguration()
      content.secondaryTextProperties.color = .secondaryLabel
      switch sections[indexPath.section] {
      case .prompts:
        let prompt = prompts[indexPath.row]
        content.text = prompt.displayName
        content.secondaryText = prompt.description.isEmpty ? nil : prompt.description
        content.image = UIImage(systemName: "text.bubble")
        cell.accessoryType = prompt.arguments.isEmpty ? .none : .disclosureIndicator
      case .resources:
        let resource = resources[indexPath.row]
        content.text = resource.displayName
        content.secondaryText =
          resource.description.isEmpty ? resource.uri : "\(resource.description)\n\(resource.uri)"
        content.image = UIImage(systemName: "doc.text")
      }
      cell.contentConfiguration = content
      return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      guard let model else { return }
      let next: UIViewController
      switch sections[indexPath.section] {
      case .prompts:
        let prompt = prompts[indexPath.row]
        next =
          prompt.arguments.isEmpty
          ? McpPreviewController(title: prompt.displayName) { await model.preview(prompt, arguments: [:]) }
          : McpArgumentsController(prompt: prompt)
      case .resources:
        let resource = resources[indexPath.row]
        next = McpPreviewController(title: resource.displayName) { await model.preview(resource) }
      }
      navigationController?.pushViewController(next, animated: true)
    }
  }

  /// A prompt's arguments, one field each; Continue reads the prompt.
  private final class McpArgumentsController: UITableViewController, UITextFieldDelegate {
    private let prompt: McpPromptSummary
    private var values: [String: String] = [:]
    private var problems: [String: String] = [:]
    private var sheet: McpContentSheet? { navigationController as? McpContentSheet }
    private var strings: ConduitStrings { sheet?.strings ?? ConduitStrings(languageTag: nil) }

    init(prompt: McpPromptSummary) {
      self.prompt = prompt
      super.init(style: .insetGrouped)
      title = prompt.displayName
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      tableView.keyboardDismissMode = .interactive
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.continueAction, style: .done, target: self, action: #selector(proceed))
    }

    @objc private func proceed() {
      view.endEditing(true)
      problems = McpContentModel.problems(prompt, values, strings: strings)
      tableView.reloadData()
      if let first = prompt.arguments.first(where: { problems[$0.name] != nil }) {
        UIAccessibility.post(notification: .announcement, argument: "\(first.label): \(problems[first.name]!)")
        return
      }
      guard let model = sheet?.model else { return }
      let prompt = self.prompt
      let arguments = McpContentModel.arguments(values)
      navigationController?.pushViewController(
        McpPreviewController(title: prompt.displayName) { await model.preview(prompt, arguments: arguments) },
        animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { prompt.arguments.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      let argument = prompt.arguments[section]
      return argument.required ? "\(argument.label) *" : argument.label
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
      problems[prompt.arguments[section].name]
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let argument = prompt.arguments[indexPath.section]
      let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
      cell.selectionStyle = .none
      let input = UITextField()
      input.text = values[argument.name]
      input.placeholder = argument.description.isEmpty ? nil : argument.description
      input.font = .preferredFont(forTextStyle: .body)
      input.adjustsFontForContentSizeCategory = true
      input.clearButtonMode = .whileEditing
      input.returnKeyType = .next
      input.delegate = self
      input.tag = indexPath.section
      input.accessibilityLabel =
        argument.required ? "\(argument.label), \(strings.requiredFieldHelper)" : argument.label
      input.accessibilityHint = problems[argument.name]
      let name = argument.name
      input.addAction(
        UIAction { [weak self, weak input] _ in self?.values[name] = input?.text ?? "" }, for: .editingChanged)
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
      return cell
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      let next = textField.tag + 1
      if next < prompt.arguments.count,
        let field = tableView.cellForRow(at: IndexPath(row: 0, section: next))?.contentView.subviews
          .first(where: { $0 is UITextField })
      {
        field.becomeFirstResponder()
      } else {
        proceed()
      }
      return true
    }
  }

  /// An item read for its preview: loading with Cancel, why it failed, or
  /// its text with its length and Insert.
  private final class McpPreviewController: UIViewController {
    private let read: () async -> McpContentModel.Preview
    private var reading: Task<Void, Never>?
    private var preview: McpContentModel.Preview = .loading
    private var sheet: McpContentSheet? { navigationController as? McpContentSheet }
    private var strings: ConduitStrings { sheet?.strings ?? ConduitStrings(languageTag: nil) }
    private let text = UITextView()
    private let count = UILabel()
    private let problem = UILabel()
    private let stack = UIStackView()
    private let loading = UIStackView()

    init(title: String, read: @escaping () async -> McpContentModel.Preview) {
      self.read = read
      super.init(nibName: nil, bundle: nil)
      self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemGroupedBackground
      text.isEditable = false
      text.isSelectable = true
      text.font = .preferredFont(forTextStyle: .body)
      text.adjustsFontForContentSizeCategory = true
      text.backgroundColor = .secondarySystemGroupedBackground
      text.layer.cornerRadius = 10
      text.layer.cornerCurve = .continuous
      text.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
      for label in [count, problem] {
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
      }
      count.textColor = .secondaryLabel
      count.textAlignment = .natural
      problem.textColor = .systemRed
      stack.axis = .vertical
      stack.spacing = 8
      for view in [problem, text, count] as [UIView] { stack.addArrangedSubview(view) }
      stack.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(stack)

      let spinner = UIActivityIndicatorView(style: .large)
      spinner.startAnimating()
      let words = UILabel()
      words.text = strings.directMcpContentLoading
      words.font = .preferredFont(forTextStyle: .body)
      words.adjustsFontForContentSizeCategory = true
      words.numberOfLines = 0
      words.textAlignment = .center
      let cancel = UIButton(configuration: .gray())
      cancel.configuration?.title = strings.cancel
      cancel.addAction(
        UIAction { [weak self] _ in
          self?.reading?.cancel()
          self?.navigationController?.popViewController(animated: true)
        }, for: .primaryActionTriggered)
      for view in [spinner, words, cancel] as [UIView] { loading.addArrangedSubview(view) }
      loading.axis = .vertical
      loading.alignment = .center
      loading.spacing = 12
      loading.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(loading)

      let margins = view.layoutMarginsGuide
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        loading.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        loading.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        loading.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
      ])
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.directMcpContentInsert, style: .done, target: self, action: #selector(insert))
      show()
      UIAccessibility.post(notification: .announcement, argument: strings.directMcpContentLoading)
      reading = Task { [weak self, read] in
        let preview = await read()
        guard let self, !Task.isCancelled else { return }
        self.preview = preview
        self.show()
      }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      // Back, or the sheet gone: nothing waits for the reply any more.
      if isMovingFromParent || navigationController?.isBeingDismissed == true { reading?.cancel() }
    }

    private func show(problem words: String? = nil) {
      loading.isHidden = preview != .loading
      switch preview {
      case .loading:
        stack.isHidden = true
        navigationItem.rightBarButtonItem?.isEnabled = false
      case .failed(let failure):
        stack.isHidden = false
        text.isHidden = true
        count.isHidden = true
        problem.text = failure.words(strings)
        problem.isHidden = false
        navigationItem.rightBarButtonItem?.isEnabled = false
        UIAccessibility.post(notification: .announcement, argument: problem.text)
      case .ready(let content):
        stack.isHidden = false
        text.isHidden = false
        count.isHidden = false
        if text.text != content { text.text = content }
        // UTF-16 units, as the standard page counts.
        count.text = strings.charCount(count: content.utf16.count)
        problem.text = words
        problem.isHidden = words == nil
        navigationItem.rightBarButtonItem?.isEnabled = true
        if let words { UIAccessibility.post(notification: .announcement, argument: words) }
      }
    }

    @objc private func insert() {
      guard case .ready(let content) = preview, let sheet else { return }
      // Nil: inserted, and the page closes the sheet.
      if let words = sheet.onInsert(content) { show(problem: words) }
    }
  }
#endif
