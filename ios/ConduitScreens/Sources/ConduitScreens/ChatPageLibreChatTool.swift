#if os(iOS)
  import ConduitStrings
  import UIKit

  /// A LibreChat run's tool call waiting on the person, above the queue's
  /// line, as Flutter's card asks it: "Approval Required", "Allow {tool} to
  /// run?" with what the tool does and its arguments (text only, in
  /// monospace, cut when very long), what went wrong (the answer could not
  /// be sent, or the edit was not a JSON object), and a button for each
  /// decision the server allows, in its order: Approve, Deny, Edit (the
  /// arguments, typed on a sheet the page shows) and Respond (what the tool
  /// returns instead, typed here, with Send Response and Cancel). A call only
  /// Respond may answer opens with its field. What the card holds scrolls in
  /// a window when the room is short, the field at its end, kept in view
  /// while it is open or typed in (as the keyboard shrinks the window); the
  /// buttons, with what went wrong, join it when the room cannot show the
  /// title and the question whole above them.
  final class ChatLibreChatToolView: UIView, UITextFieldDelegate {
    /// The request, a decision, and its text: what to send.
    var onDecide: ((String, String, String?) -> Void)?
    /// Edit pressed for the request: the page shows its sheet, from the text.
    var onEdit: ((String, String) -> Void)?
    /// The field took the keyboard (true) or let it go (false).
    var onTyping: ((Bool) -> Void)?

    /// The field has the keyboard.
    var typing: Bool { response.isFirstResponder }

    func endTyping() {
      if response.isFirstResponder { response.resignFirstResponder() }
    }

    private let title = UILabel()
    private let line = UILabel()
    private let arguments = UILabel()
    private let problem = UILabel()
    private let response = UITextField()
    private let body = UIStackView()
    private let scrollWindow = PromptWindow()
    private let column = UIStackView()
    private let approve = UIButton(configuration: .plain())
    private let reject = UIButton(configuration: .plain())
    private let edit = UIButton(configuration: .plain())
    private let respond = UIButton(configuration: .plain())
    private let cancel = UIButton(configuration: .plain())
    private let sendResponse = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([approve, reject, edit, respond, cancel, sendResponse])
    private var windowHeight: NSLayoutConstraint!
    private var windowAtLeast: NSLayoutConstraint!
    /// The buttons and what went wrong scroll in the window.
    private var outsideInWindow = false
    /// Respond's field is open in place of the decisions.
    private var responding = false
    /// The field is typed in.
    private var typingResponse = false
    /// The call's kept answer, put in once as it comes.
    private var againFill = LibreChatAgainFill()
    /// What the field was last brought into view for: again only when one
    /// of these changes, so the person's own scrolling otherwise stays.
    private var keptInView: (height: CGFloat, requestId: String, outside: Bool)?
    private var shown: (tool: ChatApprovalModel.LibreChatTool, deciding: Bool, failed: Bool, strings: ConduitStrings)?
    /// The decision pressed for the request shown, whose button shows it
    /// working while the answer is out.
    private var pressed: (requestId: String, decision: String)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      title.font = .preferredFont(forTextStyle: .headline)
      title.numberOfLines = 0
      title.accessibilityTraits = .header
      for label in [line, problem] {
        label.font = .preferredFont(forTextStyle: .footnote)
        label.numberOfLines = 0
      }
      for label in [title, line, problem] { label.adjustsFontForContentSizeCategory = true }
      line.textColor = .secondaryLabel
      problem.textColor = .systemRed
      arguments.numberOfLines = 0
      arguments.textColor = .secondaryLabel
      body.axis = .vertical
      body.spacing = 4
      body.translatesAutoresizingMaskIntoConstraints = false
      // The field never moves while typed in (a field moved out of its
      // window loses the keyboard): it is the window's last part.
      for view in [title, line, arguments, response] { body.addArrangedSubview(view) }
      body.setCustomSpacing(8, after: line)
      body.setCustomSpacing(8, after: arguments)
      scrollWindow.addSubview(body)
      scrollWindow.onHeight = { [weak self] in self?.setNeedsLayout() }
      response.font = .preferredFont(forTextStyle: .body)
      response.adjustsFontForContentSizeCategory = true
      response.borderStyle = .roundedRect
      response.returnKeyType = .send
      response.delegate = self
      response.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      response.addAction(UIAction { [weak self] _ in self?.refreshButtons() }, for: .editingChanged)
      for (button, decision) in [(approve, "approve"), (reject, "reject")] {
        button.addAction(UIAction { [weak self] _ in self?.decided(decision) }, for: .primaryActionTriggered)
      }
      edit.addAction(UIAction { [weak self] _ in self?.edited() }, for: .primaryActionTriggered)
      respond.addAction(UIAction { [weak self] _ in self?.respondTapped() }, for: .primaryActionTriggered)
      cancel.addAction(UIAction { [weak self] _ in self?.cancelled() }, for: .primaryActionTriggered)
      sendResponse.addAction(UIAction { [weak self] _ in self?.sentResponse() }, for: .primaryActionTriggered)
      for button in [approve, reject, edit, respond, cancel, sendResponse] {
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      for button in [reject, cancel] { button.configuration?.baseForegroundColor = .secondaryLabel }
      column.axis = .vertical
      column.spacing = 4
      column.translatesAutoresizingMaskIntoConstraints = false
      for view in [scrollWindow, problem, buttons] { column.addArrangedSubview(view) }
      addSubview(column)
      windowHeight = scrollWindow.heightAnchor.constraint(equalToConstant: 0)
      windowHeight.priority = UILayoutPriority(700)
      windowAtLeast = scrollWindow.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
      windowAtLeast.priority = UILayoutPriority(740)
      NSLayoutConstraint.activate([
        windowHeight,
        windowAtLeast,
        column.leadingAnchor.constraint(equalTo: leadingAnchor),
        column.trailingAnchor.constraint(equalTo: trailingAnchor),
        column.topAnchor.constraint(equalTo: topAnchor),
        column.bottomAnchor.constraint(equalTo: bottomAnchor),
        body.topAnchor.constraint(equalTo: scrollWindow.contentLayoutGuide.topAnchor),
        body.bottomAnchor.constraint(equalTo: scrollWindow.contentLayoutGuide.bottomAnchor),
        body.leadingAnchor.constraint(equalTo: scrollWindow.frameLayoutGuide.leadingAnchor),
        body.trailingAnchor.constraint(equalTo: scrollWindow.frameLayoutGuide.trailingAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ tool: ChatApprovalModel.LibreChatTool, deciding: Bool, failed: Bool, strings: ConduitStrings) {
      if shown?.tool.requestId != tool.requestId {
        scrollWindow.contentOffset = .zero
        endTyping()
        // A call only Respond may answer opens with its field.
        responding = tool.decisions == ["respond"]
        response.text = ""
        keptInView = nil
        againFill = LibreChatAgainFill()
      }
      // Put again with a response (with the card, or later, to the card
      // shown): back in its field, never over what was typed since.
      if let again = againFill.take(tool.again, touched: !(response.text ?? "").isEmpty), again.choice == "respond" {
        responding = true
        response.text = again.text
      }
      shown = (tool, deciding, failed, strings)
      title.text = strings.hermesApprovalRequired
      let question = strings.libreChatApprovalRun(tool: tool.tool.isEmpty ? strings.tools : tool.tool)
      line.text = [question, tool.description].filter { !$0.isEmpty }.joined(separator: "\n\n")
      // Text only, as the server sent it: nothing in it is a link or markup.
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      arguments.font = .monospacedSystemFont(ofSize: footnote.pointSize, weight: BoldText.code)
      arguments.text = tool.shownArguments
      arguments.isHidden = tool.arguments.isEmpty
      if failed || tool.failed {
        problem.text = (failed ? nil : tool.heldBack?.words(strings)) ?? strings.libreChatAnswerFailed
      } else if tool.refusal == "invalidArguments" {
        problem.text = strings.workspaceModelInvalidJson
      } else {
        problem.text = nil
      }
      problem.isHidden = problem.text == nil
      approve.configuration?.title = strings.hermesApprovalApproveAction
      reject.configuration?.title = strings.hermesApprovalDenyAction
      edit.configuration?.title = strings.edit
      respond.configuration?.title = strings.libreChatApprovalRespond
      cancel.configuration?.title = strings.cancel
      sendResponse.configuration?.title = strings.hermesSendResponse
      response.placeholder = strings.hermesResponse
      response.accessibilityLabel = strings.hermesResponse
      refreshButtons()
    }

    private func refreshButtons() {
      guard let shown else { return }
      let allowed = Set(shown.tool.decisions)
      for (button, decision) in [(approve, "approve"), (reject, "reject"), (edit, "edit"), (respond, "respond")] {
        button.isHidden = responding || !allowed.contains(decision)
        button.isEnabled = !shown.deciding
        button.configuration?.showsActivityIndicator =
          shown.deciding && pressed?.requestId == shown.tool.requestId && pressed?.decision == decision
      }
      response.isHidden = !responding
      response.isEnabled = !shown.deciding
      // Nothing to go back to when Respond is all the call allows.
      cancel.isHidden = !responding || shown.tool.decisions == ["respond"]
      cancel.isEnabled = !shown.deciding
      sendResponse.isHidden = !responding
      let words = (response.text ?? "").trimmingCharacters(in: HermesClarifyDraft.whitespace)
      sendResponse.isEnabled = !shown.deciding && !words.isEmpty
      sendResponse.configuration?.showsActivityIndicator =
        shown.deciding && pressed?.requestId == shown.tool.requestId && pressed?.decision == "respond"
      buttons.refresh()
      setNeedsLayout()
    }

    private func decided(_ decision: String) {
      guard let shown, !shown.deciding else { return }
      pressed = (shown.tool.requestId, decision)
      onDecide?(shown.tool.requestId, decision, nil)
    }

    private func edited() {
      guard let shown, !shown.deciding else { return }
      pressed = (shown.tool.requestId, "edit")
      let again = shown.tool.again?.choice == "edit" ? shown.tool.again?.text : nil
      onEdit?(shown.tool.requestId, again ?? shown.tool.editable)
    }

    private func respondTapped() {
      guard let shown, !shown.deciding else { return }
      responding = true
      keptInView = nil
      refreshButtons()
      response.becomeFirstResponder()
    }

    private func cancelled() {
      guard let shown, !shown.deciding else { return }
      endTyping()
      responding = false
      refreshButtons()
    }

    private func sentResponse() {
      guard let shown, !shown.deciding else { return }
      let words = (response.text ?? "").trimmingCharacters(in: HermesClarifyDraft.whitespace)
      guard !words.isEmpty else { return }
      endTyping()
      pressed = (shown.tool.requestId, "respond")
      onDecide?(shown.tool.requestId, "respond", response.text)
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      typingResponse = true
      onTyping?(true)
      setNeedsLayout()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
      typingResponse = false
      onTyping?(false)
      setNeedsLayout()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      sentResponse()
      return true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard scrollWindow.bounds.width > 0 else { return }
      scrollWindow.layoutIfNeeded()
      body.layoutIfNeeded()
      let fits = body.bounds.height
      let least = min(fits, (arguments.font ?? line.font).lineHeight * 2)
      if windowHeight.constant != fits || windowAtLeast.constant != least {
        windowHeight.constant = fits
        windowAtLeast.constant = least
        super.layoutSubviews()
        scrollWindow.layoutIfNeeded()
        body.layoutIfNeeded()
      }
      // The buttons, with what went wrong, join the window when the room
      // cannot show the title and the question whole above them: decided
      // from sizes that do not depend on where they are now.
      guard !isHidden, shown != nil else { return }
      let width = column.bounds.width
      let unbounded = CGSize(width: width, height: .greatestFiniteMagnitude)
      var outside = 0.0
      if !problem.isHidden { outside += problem.sizeThatFits(unbounded).height + column.spacing }
      let firstRow = title.sizeThatFits(unbounded).height + body.spacing + line.sizeThatFits(unbounded).height
      buttons.layoutIfNeeded()
      let rows = buttons.systemLayoutSizeFitting(
        CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
      ).height
      if rows > 0, let wanted = HermesQuestionLayout.inWindow(
        room: Double(column.bounds.height), outside: outside + Double(rows + column.spacing), must: Double(firstRow)),
        wanted != outsideInWindow
      {
        outsideInWindow = wanted
        for view in [problem, buttons] as [UIView] { view.removeFromSuperview() }
        let target = wanted ? body : column
        for view in [problem, buttons] as [UIView] { target.addArrangedSubview(view) }
        if wanted { DispatchQueue.main.async { [weak self] in self?.scrollWindow.flashScrollIndicators() } }
        setNeedsLayout()
        super.layoutSubviews()
        scrollWindow.layoutIfNeeded()
        body.layoutIfNeeded()
      }
      keepResponseInView()
    }

    /// The open field in view, with Send Response below it when both fit:
    /// always while it is typed in (the keyboard shrinks the window), else
    /// once each time the window, the request or the buttons' place change.
    private func keepResponseInView() {
      guard responding, !response.isHidden, let requestId = shown?.tool.requestId else { return }
      let window = scrollWindow.bounds.height
      guard window > 0 else { return }
      let now = (height: window, requestId: requestId, outside: outsideInWindow)
      let changed = keptInView.map { $0.height != now.height || $0.requestId != now.requestId || $0.outside != now.outside } ?? true
      guard typingResponse || changed else { return }
      keptInView = now
      let field = response.convert(response.bounds, to: body)
      var target = field
      if outsideInWindow {
        let below = buttons.convert(buttons.bounds, to: body)
        if below.maxY - field.minY <= window { target = field.union(below) }
      }
      let offset = scrollWindow.contentOffset.y
      guard target.maxY > offset + window || target.minY < offset else { return }
      let fits = body.bounds.height
      scrollWindow.contentOffset.y = min(max(0, target.maxY - window), max(0, fits - window))
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
        || previous?.legibilityWeight != traitCollection.legibilityWeight, let shown
      else { return }
      show(shown.tool, deciding: shown.deciding, failed: shown.failed, strings: shown.strings)
    }
  }

  /// A LibreChat tool call's Edit: its arguments as JSON in a text view the
  /// height of the sheet, with Cancel and Send. Send with text that is not a
  /// JSON object keeps the sheet open and says so under the text (VoiceOver
  /// reads it out); nothing is sent until it is one. It closes when its card
  /// goes.
  final class LibreChatEditSheet: UINavigationController {
    let requestId: String

    init(requestId: String, text: String, strings: ConduitStrings, send: @escaping (String) -> Void) {
      self.requestId = requestId
      super.init(rootViewController: LibreChatEditController(text: text, strings: strings, send: send))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
  }

  private final class LibreChatEditController: UIViewController, UITextViewDelegate {
    private let textView = UITextView()
    private let invalid = UILabel()
    private let strings: ConduitStrings
    private let send: (String) -> Void

    init(text: String, strings: ConduitStrings, send: @escaping (String) -> Void) {
      self.strings = strings
      self.send = send
      super.init(nibName: nil, bundle: nil)
      textView.text = text
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      title = strings.libreChatApprovalArguments
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.send, primaryAction: UIAction { [weak self] _ in self?.sent() })
      navigationItem.rightBarButtonItem?.style = .done
      // JSON as typed: no curly quotes, dashes or capitals put in.
      sizeText()
      textView.autocapitalizationType = .none
      textView.autocorrectionType = .no
      textView.spellCheckingType = .no
      textView.smartQuotesType = .no
      textView.smartDashesType = .no
      textView.smartInsertDeleteType = .no
      textView.backgroundColor = .clear
      textView.accessibilityLabel = strings.libreChatApprovalArguments
      textView.delegate = self
      invalid.font = .preferredFont(forTextStyle: .footnote)
      invalid.adjustsFontForContentSizeCategory = true
      invalid.numberOfLines = 0
      invalid.textColor = .systemRed
      invalid.text = strings.workspaceModelInvalidJson
      invalid.isHidden = true
      let stack = UIStackView(arrangedSubviews: [textView, invalid])
      stack.axis = .vertical
      stack.spacing = 8
      stack.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        // Above the keyboard, so what is typed stays in sight.
        stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8),
      ])
    }

    /// The card's own monospace size for arguments (the footnote style at
    /// the text size), so the editor reads as the card does at any size.
    private func sizeText() {
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      textView.font = .monospacedSystemFont(ofSize: footnote.pointSize, weight: BoldText.code)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
        || previous?.legibilityWeight != traitCollection.legibilityWeight
      { sizeText() }
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      textView.becomeFirstResponder()
    }

    func textViewDidChange(_ textView: UITextView) {
      invalid.isHidden = true
    }

    private func sent() {
      let text = textView.text ?? ""
      guard LibreChatEditedArguments.isObject(text) else {
        invalid.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: strings.workspaceModelInvalidJson)
        return
      }
      dismiss(animated: true)
      send(text)
    }
  }
#endif
