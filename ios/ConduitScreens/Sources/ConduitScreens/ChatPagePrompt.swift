#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import SafariServices
  import UIKit

  /// A tool's approval, a confirmation or questions Open WebUI waits on,
  /// above the queue's line, as Flutter's composer shows them: for an
  /// approval, the tool's name (or the server's title), its arguments in
  /// monospace (or the server's words), what went wrong if the last answer
  /// failed, and Deny and Approve (Cancel and Confirm); for questions,
  /// `ChatPromptQuestionsView`; for an MCP server's form,
  /// `ChatPromptFormView`; for a Hermes approval, `ChatHermesApprovalView`;
  /// for a Hermes question, `ChatHermesQuestionView`; for a Direct MCP
  /// approval, `ChatMcpApprovalView`; for a LibreChat run's tool call,
  /// `ChatLibreChatToolView`, and for its question, `ChatHermesQuestionView`.
  /// Plain, on the page's own background.
  final class ChatPromptCard: UIView {
    var onDecide: ((String, Bool) -> Void)?
    var onAnswer: ((String, [ChatPromptAnswerItem]) -> Void)?
    var onChoice: ((String, String) -> Void)? {
      get { hermes.onChoice }
      set { hermes.onChoice = newValue }
    }
    var onMcpChoice: ((String, String) -> Void)? {
      get { mcp.onChoice }
      set { mcp.onChoice = newValue }
    }
    var onMcpAlways: ((String) -> Void)? {
      get { mcp.onAlways }
      set { mcp.onAlways = newValue }
    }
    /// The Always Allow confirmation up for the card's Direct MCP approval:
    /// it closes with the approval.
    weak var confirming: UIViewController?
    var onHermesAnswer: ((String, [HermesClarifyAnswer], String?) -> Void)? {
      get { hermesQuestion.onAnswer }
      set { hermesQuestion.onAnswer = newValue }
    }
    var onLibreChatAnswer: ((String, [Int], String) -> Void)? {
      get { hermesQuestion.onLibreChatAnswer }
      set { hermesQuestion.onLibreChatAnswer = newValue }
    }
    var onLibreChatDecide: ((String, String, String?) -> Void)? {
      get { libreChatTool.onDecide }
      set { libreChatTool.onDecide = newValue }
    }
    var onLibreChatEdit: ((String, String) -> Void)? {
      get { libreChatTool.onEdit }
      set { libreChatTool.onEdit = newValue }
    }
    /// The Edit sheet up for the card's LibreChat tool call: it closes with
    /// the call.
    weak var editing: LibreChatEditSheet?
    var onTyping: ((Bool) -> Void)? {
      didSet {
        questions.onTyping = onTyping
        form.onTyping = onTyping
        hermesQuestion.onTyping = onTyping
        libreChatTool.onTyping = onTyping
      }
    }
    var onElicit: ((String, ChatElicitationAction, [ChatElicitationValueDto]) -> Void)? {
      get { form.onElicit }
      set { form.onElicit = newValue }
    }
    var onOpenLink: ((URL, @escaping (Bool) -> Void) -> Void)? {
      get { form.onOpenLink }
      set { form.onOpenLink = newValue }
    }

    /// A field of the card has the keyboard.
    var typing: Bool { questions.typing || form.typing || hermesQuestion.typing || libreChatTool.typing }

    func endTyping() {
      questions.endTyping()
      form.endTyping()
      hermesQuestion.endTyping()
      libreChatTool.endTyping()
    }

    /// The card goes: the keyboard with it, and a typed password or secret.
    func forget() {
      questions.endTyping()
      form.endTyping()
      hermesQuestion.forget()
      libreChatTool.endTyping()
    }

    private let title = UILabel()
    private let message = UILabel()
    private let scroll = UIScrollView()
    private let problem = UILabel()
    private let refuse = UIButton(configuration: .plain())
    private let approve = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([refuse, approve])
    private let decision = UIStackView()
    /// The page's own colour behind the card, out to the page's edges: the
    /// transcript scrolls under the card, and its text must not show through
    /// the card's (`wirePrompt` sets its edges and colour).
    let backing = UIView()
    private let questions = ChatPromptQuestionsView()
    private let form = ChatPromptFormView()
    private let hermes = ChatHermesApprovalView()
    private let hermesQuestion = ChatHermesQuestionView()
    private let mcp = ChatMcpApprovalView()
    private let libreChatTool = ChatLibreChatToolView()
    private var scrollHeight: NSLayoutConstraint!
    private var scrollAtLeast: NSLayoutConstraint!
    private var shownId: String?
    /// What was shown last, drawn again when the text size changes (the
    /// monospace font and the buttons' arrangement do not follow it).
    private var last:
      (
        prompt: ChatPromptDto, arrival: Int, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
        invalidField: String?, strings: ConduitStrings
      )?

    override init(frame: CGRect) {
      super.init(frame: frame)
      title.font = .preferredFont(forTextStyle: .headline)
      title.adjustsFontForContentSizeCategory = true
      title.numberOfLines = 0
      title.textColor = .label
      title.accessibilityTraits = .header
      message.numberOfLines = 0
      message.textColor = .secondaryLabel
      message.translatesAutoresizingMaskIntoConstraints = false
      scroll.addSubview(message)
      problem.font = .preferredFont(forTextStyle: .footnote)
      problem.adjustsFontForContentSizeCategory = true
      problem.numberOfLines = 0
      problem.textColor = .systemRed
      for button in [refuse, approve] {
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      refuse.addAction(UIAction { [weak self] _ in self?.decide(false) }, for: .primaryActionTriggered)
      approve.addAction(UIAction { [weak self] _ in self?.decide(true) }, for: .primaryActionTriggered)
      for view in [title, scroll, problem, buttons] { decision.addArrangedSubview(view) }
      decision.axis = .vertical
      decision.spacing = 4
      questions.onAnswer = { [weak self] id, answers in self?.onAnswer?(id, answers) }
      questions.onDecline = { [weak self] id in self?.onDecide?(id, false) }
      form.isHidden = true
      hermesQuestion.isHidden = true
      mcp.isHidden = true
      libreChatTool.isHidden = true
      let column = UIStackView(
        arrangedSubviews: [decision, questions, form, hermes, hermesQuestion, mcp, libreChatTool])
      column.axis = .vertical
      column.translatesAutoresizingMaskIntoConstraints = false
      backing.translatesAutoresizingMaskIntoConstraints = false
      backing.isUserInteractionEnabled = false
      addSubview(backing)
      addSubview(column)
      // The message's window gives way when the page has no more room above
      // the message box, down to a line or so.
      scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
      scrollHeight.priority = UILayoutPriority(700)
      scrollAtLeast = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
      scrollAtLeast.priority = UILayoutPriority(740)
      NSLayoutConstraint.activate([
        scrollAtLeast,
        column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
        column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        column.topAnchor.constraint(equalTo: topAnchor),
        column.bottomAnchor.constraint(equalTo: bottomAnchor),
        message.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        message.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        message.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor),
        message.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor),
        scrollHeight,
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(
      _ prompt: ChatPromptDto, arrival: Int = 0, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      invalidField: String? = nil, strings: ConduitStrings
    ) {
      last = (prompt, arrival, deciding, failed, refusal, invalidField, strings)
      hermes.isHidden = true
      mcp.isHidden = true
      libreChatTool.endTyping()
      libreChatTool.isHidden = true
      hermesQuestion.forget()
      hermesQuestion.isHidden = true
      let fills = prompt.kind == .elicitation
      form.isHidden = !fills
      if !fills { form.endTyping() }
      if fills {
        decision.isHidden = true
        questions.endTyping()
        questions.isHidden = true
        form.show(
          prompt, arrival: arrival, deciding: deciding, failed: failed, refusal: refusal, invalidField: invalidField,
          strings: strings)
        return
      }
      let asks = prompt.kind == .askUser
      decision.isHidden = asks
      if !asks { questions.endTyping() }
      questions.isHidden = !asks
      if asks {
        questions.show(prompt, deciding: deciding, failed: failed, refusal: refusal, strings: strings)
        return
      }
      let approval = prompt.kind == .toolApproval
      shownId = prompt.id
      title.text = prompt.title.isEmpty ? (approval ? strings.hermesApprovalRequired : strings.confirm) : prompt.title
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      message.font =
        approval ? .monospacedSystemFont(ofSize: footnote.pointSize, weight: .regular) : footnote
      message.text = prompt.message
      scroll.isHidden = prompt.message.isEmpty
      problem.text = refusal?.words(strings) ?? strings.errorMessage
      problem.isHidden = !failed
      refuse.configuration?.title = approval ? strings.hermesApprovalDenyAction : strings.cancel
      refuse.configuration?.baseForegroundColor = .secondaryLabel
      approve.configuration?.title = approval ? strings.hermesApprovalApproveAction : strings.confirm
      approve.configuration?.showsActivityIndicator = deciding
      for button in [refuse, approve] { button.isEnabled = !deciding }
      buttons.refresh()
      setNeedsLayout()
    }

    /// A Hermes approval in place of an Open WebUI prompt.
    func show(
      _ approval: ChatApprovalModel.Approval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      strings: ConduitStrings
    ) {
      last = nil
      endTyping()
      decision.isHidden = true
      questions.isHidden = true
      form.isHidden = true
      hermesQuestion.forget()
      hermesQuestion.isHidden = true
      mcp.isHidden = true
      libreChatTool.isHidden = true
      hermes.isHidden = false
      hermes.show(approval, deciding: deciding, failed: failed, refusal: refusal, strings: strings)
    }

    /// A Direct MCP approval in place of an Open WebUI prompt.
    func show(
      _ approval: ChatApprovalModel.McpApproval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      strings: ConduitStrings
    ) {
      last = nil
      endTyping()
      decision.isHidden = true
      questions.isHidden = true
      form.isHidden = true
      hermes.isHidden = true
      hermesQuestion.forget()
      hermesQuestion.isHidden = true
      libreChatTool.isHidden = true
      mcp.isHidden = false
      mcp.show(approval, deciding: deciding, failed: failed, refusal: refusal, strings: strings)
    }

    /// A Hermes question in place of an Open WebUI prompt.
    func show(
      _ question: ChatApprovalModel.Question, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?, sent: Bool,
      strings: ConduitStrings
    ) {
      last = nil
      questions.endTyping()
      form.endTyping()
      decision.isHidden = true
      questions.isHidden = true
      form.isHidden = true
      hermes.isHidden = true
      mcp.isHidden = true
      libreChatTool.endTyping()
      libreChatTool.isHidden = true
      hermesQuestion.isHidden = false
      hermesQuestion.show(question, deciding: deciding, failed: failed, refusal: refusal, sent: sent, strings: strings)
    }

    /// A LibreChat run's tool call in place of an Open WebUI prompt.
    func show(
      _ tool: ChatApprovalModel.LibreChatTool, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      strings: ConduitStrings
    ) {
      last = nil
      questions.endTyping()
      form.endTyping()
      decision.isHidden = true
      questions.isHidden = true
      form.isHidden = true
      hermes.isHidden = true
      hermesQuestion.forget()
      hermesQuestion.isHidden = true
      mcp.isHidden = true
      libreChatTool.isHidden = false
      libreChatTool.show(tool, deciding: deciding, failed: failed, refusal: refusal, strings: strings)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      // As tall as its words, up to 240 points or a third of the screen
      // (Flutter's card: the smaller of 240 and 30%), then it scrolls.
      let screen = window?.windowScene?.screen.bounds.height ?? 800
      let fits = message.sizeThatFits(CGSize(width: scroll.bounds.width, height: .greatestFiniteMagnitude)).height
      let height = scroll.isHidden ? 0 : min(fits, min(240, screen * 0.3))
      let least = min(height, message.font.lineHeight * 2)
      if scrollHeight.constant != height || scrollAtLeast.constant != least {
        scrollHeight.constant = height
        scrollAtLeast.constant = least
        super.layoutSubviews()
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory, let last
      else { return }
      show(
        last.prompt, arrival: last.arrival, deciding: last.deciding, failed: last.failed, refusal: last.refusal,
        invalidField: last.invalidField, strings: last.strings)
    }

    private func decide(_ approved: Bool) {
      guard let shownId else { return }
      onDecide?(shownId, approved)
    }
  }

  extension ChatPageContentController {
    /// The prompt's card, put between the recordings' line and the queue's,
    /// where Flutter's composer has it.
    func wirePrompt() {
      promptCard.isHidden = true
      if let index = stack.arrangedSubviews.firstIndex(of: queueRow) {
        stack.insertArrangedSubview(promptCard, at: index)
        NSLayoutConstraint.activate([
          promptCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
          // Out to the page's edges, and over the gaps above and below.
          promptCard.backing.leadingAnchor.constraint(equalTo: view.leadingAnchor),
          promptCard.backing.trailingAnchor.constraint(equalTo: view.trailingAnchor),
          promptCard.backing.topAnchor.constraint(equalTo: promptCard.topAnchor, constant: -stack.spacing),
          promptCard.backing.bottomAnchor.constraint(equalTo: promptCard.bottomAnchor, constant: stack.spacing),
        ])
      }
      // The stack never reaches above the navigation bar, whatever the card
      // holds and however large the text: the card's scrolling window takes
      // the shortfall.
      stack.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 8).isActive = true
      promptCard.onDecide = { [weak self] id, approved in
        guard let prompt = self?.prompt else { return }
        Task { await prompt.decide(id, approved: approved) }
      }
      promptCard.onAnswer = { [weak self] id, answers in
        guard let prompt = self?.prompt else { return }
        Task { await prompt.answer(id, answers) }
      }
      // While the card's own field has the keyboard, the message box steps
      // aside so the card has its room (at the largest text sizes nothing
      // else would show the field); the draft in it is not touched.
      promptCard.onTyping = { [weak self] typing in
        guard let self else { return }
        self.composer.isHidden = self.facts.readOnly || typing
        self.view.setNeedsLayout()
      }
      promptCard.onElicit = { [weak self] id, action, values in
        guard let prompt = self?.prompt else { return }
        Task { await prompt.elicit(id, action, values) }
      }
      promptCard.onOpenLink = { [weak self] url, done in self?.openFormLink(url, done) ?? done(false) }
      promptCard.onChoice = { [weak self] requestId, choice in
        guard let approval = self?.approval else { return }
        Task { await approval.choose(requestId, choice) }
      }
      promptCard.onMcpChoice = promptCard.onChoice
      promptCard.onMcpAlways = { [weak self] requestId in self?.confirmAlways(requestId) }
      // The value is only passed on: the answer call is the last to hold it.
      promptCard.onHermesAnswer = { [weak self] requestId, answers, value in
        guard let approval = self?.approval else { return }
        Task { [weak self] in
          let answered = await approval.answer(requestId, answers: answers, value: value)
          if answered == .settledElsewhere { self?.sayAlreadyAnswered() }
        }
      }
      promptCard.onLibreChatDecide = { [weak self] requestId, decision, text in
        guard let approval = self?.approval else { return }
        Task { await approval.decide(requestId, decision, text: text) }
      }
      promptCard.onLibreChatEdit = { [weak self] requestId, text in self?.editLibreChatCall(requestId, text) }
      promptCard.onLibreChatAnswer = { [weak self] requestId, places, words in
        guard let approval = self?.approval else { return }
        Task { await approval.answerLibreChat(requestId, places: places, words: words) }
      }
      prompt?.onChange = { [weak self] in self?.showPrompt() }
      approval?.onChange = { [weak self] in self?.showPrompt() }
    }

    /// The card while an approval, a confirmation or questions wait in the
    /// chat shown (none in a read-only chat, whose box is not offered). A
    /// prompt the page does not draw steps it aside to Flutter's page, once.
    /// An Open WebUI prompt and a Hermes approval never wait in one chat (a
    /// chat is an Open WebUI one or a Hermes session); were both there, the
    /// Open WebUI prompt shows first, as on Flutter's page.
    func showPrompt() {
      guard let prompt else { return }
      switch prompt.takeArrival() {
      case .card(let arrived):
        let approval = arrived.kind == .toolApproval
        let words =
          if let first = arrived.questions.first, arrived.kind == .askUser {
            "\(first.header), \(first.question)"
          } else if arrived.kind == .elicitation {
            [arrived.title.isEmpty ? strings.openWebUiElicitationTitle : arrived.title,
             arrived.message.split(separator: "\n").first.map(String.init) ?? ""]
              .filter { !$0.isEmpty }.joined(separator: ", ")
          } else if arrived.title.isEmpty {
            approval ? strings.hermesApprovalRequired : strings.confirm
          } else {
            approval ? "\(strings.hermesApprovalRequired), \(arrived.title)" : arrived.title
          }
        UIAccessibility.post(notification: .announcement, argument: words)
      case .standardPage:
        handOff?(.stepAside)
      case .none:
        break
      }
      if case .none = prompt.shown, let arrived = approval?.takeArrival() {
        UIAccessibility.post(notification: .announcement, argument: announcement(arrived))
      }
      promptCard.backing.backgroundColor = view.backgroundColor
      var shown = false
      if case .card(let waiting) = prompt.shown, !facts.readOnly {
        promptCard.show(
          waiting, arrival: prompt.arrival, deciding: prompt.deciding != nil, failed: prompt.failed,
          refusal: prompt.refusal, invalidField: prompt.invalidField, strings: strings)
        shown = true
      } else if let approval, let waiting = approval.approval, !facts.readOnly {
        promptCard.show(
          waiting, deciding: approval.busy, failed: approval.failed, refusal: approval.refusal, strings: strings)
        shown = true
      } else if let approval, let waiting = approval.mcp, !facts.readOnly {
        promptCard.show(
          waiting, deciding: approval.busy, failed: approval.failed, refusal: approval.refusal, strings: strings)
        shown = true
      } else if let approval, let waiting = approval.libreChatTool, !facts.readOnly {
        promptCard.show(
          waiting, deciding: approval.busy, failed: approval.failed, refusal: approval.refusal, strings: strings)
        shown = true
      } else if let approval, let waiting = approval.question, !facts.readOnly {
        promptCard.show(
          waiting, deciding: approval.busy, failed: approval.failed, refusal: approval.refusal, sent: approval.sent,
          strings: strings)
        shown = true
      }
      // The card going takes the keyboard its field had (the message box
      // comes back), and any password or secret typed into it.
      if !shown { promptCard.forget() }
      // An Always Allow asked about for an approval no longer shown (Stop,
      // its time limit, answered elsewhere, another chat): the question goes.
      if let alert = promptCard.confirming, approval?.confirming == nil {
        approval?.cancelAlways()
        alert.dismiss(animated: true)
      }
      // An Edit open for a LibreChat call no longer shown (Stop, answered on
      // Flutter's card, another chat): the sheet goes, sending nothing.
      if let sheet = promptCard.editing, approval?.libreChatTool?.requestId != sheet.requestId {
        sheet.dismiss(animated: true)
      }
      guard promptCard.isHidden == shown else { return }
      let change = {
        self.promptCard.isHidden = !shown
        self.promptCard.alpha = shown ? 1 : 0
        self.view.layoutIfNeeded()
      }
      if UIAccessibility.isReduceMotionEnabled || view.window == nil {
        change()
      } else {
        UIView.animate(
          withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: change)
      }
    }

    /// A link-mode form's page, in a Safari view over the page, only on its
    /// card's Open in Browser: told whether it showed.
    func openFormLink(_ url: URL, _ done: @escaping (Bool) -> Void) {
      guard view.window != nil, presentedViewController == nil else { return done(false) }
      promptCard.endTyping()
      let safari = SFSafariViewController(url: url)
      safari.modalPresentationStyle = .overFullScreen
      present(safari, animated: true) { done(true) }
    }
  
    /// Always Allow pressed on a Direct MCP approval: asked first, as on
    /// Flutter's card, and sent only on the confirm.
    private func confirmAlways(_ requestId: String) {
      guard let approval, let mcp = approval.askAlways(requestId) else { return }
      let alert = UIAlertController(
        title: strings.directMcpApprovalAlwaysTitle,
        message: strings.directMcpApprovalAlwaysMessage(serverName: mcp.serverName, toolName: mcp.toolName),
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel) { _ in approval.cancelAlways() })
      alert.addAction(
        UIAlertAction(title: strings.directMcpApprovalAllowAlways, style: .default) { _ in
          Task { await approval.confirmAlways(requestId) }
        })
      promptCard.confirming = alert
      chatOpened.add(alert)
      presentOnTop(alert)
    }

    /// Edit pressed on a LibreChat tool call: its arguments on a sheet, sent
    /// only as a JSON object.
    private func editLibreChatCall(_ requestId: String, _ text: String) {
      guard let approval, approval.libreChatTool?.requestId == requestId, !approval.busy else { return }
      let sheet = LibreChatEditSheet(requestId: requestId, text: text, strings: strings) { edited in
        Task { await approval.decide(requestId, "edit", text: edited) }
      }
      dress(sheet)
      promptCard.editing = sheet
      chatOpened.add(sheet)
      presentOnTop(sheet)
    }

    /// What VoiceOver says as a Hermes approval or question, a Direct MCP
    /// approval, or a LibreChat run's tool call or question, arrives.
    private func announcement(_ arrived: ChatApprovalModel.Shown) -> String {
      switch arrived {
      case .libreChatTool(let tool):
        return "\(strings.hermesApprovalRequired), \(strings.libreChatApprovalRun(tool: tool.tool.isEmpty ? strings.tools : tool.tool))"
      case .question(let question) where question.libreChat != nil:
        let ask = question.libreChat
        let place = ask?.progress.map { strings.libreChatQuestionProgress(current: $0.current, total: $0.total) }
        return [place, ask?.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
      case .mcp(let mcp):
        return "\(strings.directMcpApprovalTitle), \(mcp.serverName) · \(mcp.toolName)"
      case .approval(let approval):
        return "\(strings.hermesApprovalRequired), \(approval.summary.isEmpty ? strings.hermesApprovalFallback : approval.summary)"
      case .question(let question):
        let title =
          switch question.kind {
          case .clarify: strings.hermesClarificationTitle
          case .sudo: strings.hermesSudoTitle
          case .secret: strings.hermesSecretTitle
          case .mcpSetup: strings.hermesMcpSetupTitle
          }
        var words = question.prompt
        if words.isEmpty, case .clarify(let questions) = question.kind { words = questions.first?.text ?? "" }
        return words.isEmpty ? title : "\(title), \(words)"
      }
    }

    /// The question was answered elsewhere, or expired, before this answer
    /// reached Hermes: it was not sent, and its card has gone.
    private func sayAlreadyAnswered() {
      let alert = UIAlertController(title: nil, message: strings.hermesClarifyAlreadySettled, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.ok, style: .default))
      chatOpened.add(alert)
      presentOnTop(alert)
    }
  }
#endif
