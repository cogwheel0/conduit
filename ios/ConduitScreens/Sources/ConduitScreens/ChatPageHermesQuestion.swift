#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A question Hermes waits on, above the queue's line, as Flutter's cards
  /// ask them: a clarify form (every question at once, each with its choices,
  /// own words and Skip; one answered on another surface shown read only),
  /// a sudo password or a secret typed into a secure field with Skip and
  /// Send, or an MCP server's set-up with Not Now and Set Up. A plain reply
  /// comes as a form of one question. What went wrong if the last answer
  /// failed, and "Response sent" once Hermes took it. Plain, in the prompt
  /// card's language; what the question holds scrolls in a window when the
  /// room is short, with the buttons always below.
  ///
  /// A typed password or secret lives only in its secure field, until it is
  /// read for the one answer that sends it: the field is emptied once the
  /// answer is taken, on Skip, and whenever the card shows another request
  /// or goes ([forget]).
  ///
  /// A LibreChat run's question comes as a form of one question, titled by
  /// it, with its place among the run's questions ("Question 1 of 2") and
  /// what it adds below, and no Skip: answered by the places of the choices
  /// picked or by the words typed, one or the other.
  final class ChatHermesQuestionView: UIView, UITextFieldDelegate {
    /// The request, a form's answers, and a value: what to send.
    var onAnswer: ((String, [HermesClarifyAnswer], String?) -> Void)?
    /// A LibreChat question's request, the places picked, and the words.
    var onLibreChatAnswer: ((String, [Int], String) -> Void)?
    /// A field took the keyboard (true) or let it go (false): the page gives
    /// the card the message box's room meanwhile.
    var onTyping: ((Bool) -> Void)?

    /// A field of the card has the keyboard.
    var typing: Bool { editing != nil }

    private let title = UILabel()
    private let progress = UILabel()
    private let prompt = UILabel()
    private let body = UIStackView()
    /// What the question holds (a form's questions, the secure field), in
    /// the window's body; the title, prompt and hint join it there when the
    /// room is short ([hold]).
    private let content = UIStackView()
    /// The title, prompt and hint are in the window, scrolling with what
    /// the question holds: the room above the message box is too short to
    /// show them and the question's first part whole.
    private var inWindow = false
    /// What the window's start was last set for: set again only when one of
    /// these changes, so the person's own scrolling stays.
    private var startedFor: (inWindow: Bool, height: CGFloat, requestId: String)?
    private let scrollWindow = PromptWindow()
    private let hint = UILabel()
    private let problem = UILabel()
    private let sentLine = UILabel()
    private let secure = SecretTextField()
    private let skip = UIButton(configuration: .plain())
    private let send = UIButton(configuration: .plain())
    private let notNow = UIButton(configuration: .plain())
    private let setUp = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([skip, notNow, send, setUp])
    private let headerRow = UIStackView()
    private let column = UIStackView()
    private var windowHeight: NSLayoutConstraint!
    private var windowAtLeast: NSLayoutConstraint!

    private var shown: (question: ChatApprovalModel.Question, deciding: Bool, failed: Bool, sent: Bool)?
    /// The request last answered here, whose button shows it working while
    /// an answer is out (one out for another request only holds this one).
    private var pressed: String?
    private var strings: ConduitStrings?
    /// The rows picked in each question, in the order picked: what the
    /// drafts' choices are the values of.
    private var picked: [String: [Int]] = [:]
    /// A form's answers as given so far, by question.
    private var drafts: [String: HermesClarifyDraft] = [:]
    /// A LibreChat question's kept answer, put in once as it comes.
    private var againFill = LibreChatAgainFill()
    /// Each open question's controls, by question: made once for the
    /// request, and only updated after, so a field keeps the keyboard.
    private var controls: [String: Controls] = [:]
    /// Each question's section in the body, by question.
    private var sections: [String: UIView] = [:]
    private struct Controls {
      var choices: [(value: String, recommended: Bool, button: UIButton)]
      var field: UITextField
      var skip: UIButton
      var multiSelect: Bool
    }
    /// The field with the keyboard.
    private weak var editing: UITextField?
    /// What the body was made for: made again only for another request, or
    /// another language or text size.
    private var builtFor: (requestId: String, language: String?)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      title.font = .preferredFont(forTextStyle: .headline)
      title.numberOfLines = 0
      title.accessibilityTraits = .header
      progress.font = .preferredFont(forTextStyle: .footnote)
      progress.textColor = .secondaryLabel
      progress.setContentHuggingPriority(.required, for: .horizontal)
      progress.setContentCompressionResistancePriority(.required, for: .horizontal)
      for label in [prompt, hint, problem, sentLine] {
        label.font = .preferredFont(forTextStyle: .footnote)
        label.numberOfLines = 0
      }
      for label in [title, progress, prompt, hint, problem, sentLine] { label.adjustsFontForContentSizeCategory = true }
      prompt.textColor = .secondaryLabel
      hint.textColor = .secondaryLabel
      problem.textColor = .systemRed
      sentLine.textColor = .systemGreen
      configureSecure()
      for button in [skip, send, notNow, setUp] {
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      for button in [skip, notNow] { button.configuration?.baseForegroundColor = .secondaryLabel }
      skip.addAction(UIAction { [weak self] _ in self?.skipped() }, for: .primaryActionTriggered)
      send.addAction(UIAction { [weak self] _ in self?.sent() }, for: .primaryActionTriggered)
      notNow.addAction(UIAction { [weak self] _ in self?.setUp(false) }, for: .primaryActionTriggered)
      setUp.addAction(UIAction { [weak self] _ in self?.setUp(true) }, for: .primaryActionTriggered)
      for view in [title, progress] { headerRow.addArrangedSubview(view) }
      headerRow.axis = .horizontal
      headerRow.alignment = .firstBaseline
      headerRow.spacing = 8
      body.axis = .vertical
      body.spacing = 4
      body.translatesAutoresizingMaskIntoConstraints = false
      content.axis = .vertical
      content.spacing = 8
      body.addArrangedSubview(content)
      scrollWindow.addSubview(body)
      // The keyboard can resize the page's stack without this view's own
      // layout running: the window says when its height changes.
      scrollWindow.onHeight = { [weak self] in self?.setNeedsLayout() }
      column.axis = .vertical
      column.spacing = 4
      column.translatesAutoresizingMaskIntoConstraints = false
      for view in [headerRow, prompt, scrollWindow, hint, problem, sentLine, buttons] { column.addArrangedSubview(view) }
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

    /// The password or secret field: masked, with nothing learned, suggested
    /// or corrected from what is typed, and nothing filled in or saved for
    /// it by the system.
    private func configureSecure() {
      secure.isSecureTextEntry = true
      secure.autocorrectionType = .no
      secure.spellCheckingType = .no
      secure.autocapitalizationType = .none
      secure.smartDashesType = .no
      secure.smartQuotesType = .no
      secure.smartInsertDeleteType = .no
      if #available(iOS 17.0, *) { secure.inlinePredictionType = .no }
      secure.textContentType = nil
      secure.font = .preferredFont(forTextStyle: .body)
      secure.adjustsFontForContentSizeCategory = true
      secure.borderStyle = .roundedRect
      secure.returnKeyType = .send
      secure.delegate = self
      secure.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      secure.addAction(UIAction { [weak self] _ in self?.refreshButtons() }, for: .editingChanged)
    }

    func show(
      _ question: ChatApprovalModel.Question, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?, sent: Bool,
      strings: ConduitStrings
    ) {
      if shown?.question.requestId != question.requestId {
        forget()
        drafts = [:]
        picked = [:]
        builtFor = nil
        scrollWindow.contentOffset = .zero
        againFill = LibreChatAgainFill()
      }
      // What was kept for it, as it comes (with the card, or later, to the
      // card shown), never over what was picked or typed since.
      if case .clarify(let questions) = question.kind, let asked = questions.first, question.libreChat != nil {
        let draft = drafts[asked.id] ?? HermesClarifyDraft()
        if let again = againFill.take(
          question.libreChat?.again, touched: !draft.choices.isEmpty || !draft.text.isEmpty)
        {
          refill(asked, with: again)
        }
      }
      // Taken: nothing typed for it stays.
      if sent { secure.text = "" }
      shown = (question, deciding, sent ? false : failed, sent)
      self.strings = strings
      let heading =
        switch question.kind {
        case .clarify where question.libreChat != nil: question.libreChat?.title ?? ""
        case .clarify: strings.hermesClarificationTitle
        case .sudo: strings.hermesSudoTitle
        case .secret: strings.hermesSecretTitle
        case .mcpSetup: strings.hermesMcpSetupTitle
        }
      // Wrapped between words, never hyphenated.
      let unbroken = NSMutableParagraphStyle()
      unbroken.hyphenationFactor = 0
      unbroken.usesDefaultHyphenation = false
      title.attributedText = NSAttributedString(string: heading, attributes: [.paragraphStyle: unbroken])
      title.accessibilityLabel = heading
      var words = question.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
      if case .mcpSetup(let server, let action) = question.kind {
        let line = [action, server].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
          .joined(separator: " ")
        words = [words, line].filter { !$0.isEmpty }.joined(separator: "\n")
      }
      // A form says it all in its questions (a plain reply's prompt is its
      // one question's text), as Flutter's form card has it.
      if case .clarify = question.kind, question.libreChat == nil { words = "" }
      prompt.text = words
      prompt.isHidden = words.isEmpty
      // A LibreChat answer the services refused (a picked choice that gives
      // no answer) says so, apart from one that could not be sent; the
      // choice stays picked, to change.
      let refused = question.libreChat?.refusal != nil && shown?.failed != true && question.libreChat?.failed != true
      problem.text = {
        if refused { return strings.validationMissingRequired }
        if shown?.failed == true, let refusal { return refusal.words(strings) }
        if shown?.failed != true, let heldBack = question.libreChat?.heldBack { return heldBack.words(strings) }
        if question.libreChat != nil { return strings.libreChatAnswerFailed }
        if case .clarify = question.kind { return strings.hermesClarifySendFailed }
        return strings.errorMessage
      }()
      problem.isHidden = shown?.failed != true && question.libreChat?.failed != true && !refused
      sentLine.text = strings.hermesResponseSent
      sentLine.isHidden = !sent
      secure.placeholder = strings.hermesSensitiveResponse
      secure.accessibilityLabel = strings.hermesSensitiveResponse
      skip.configuration?.title = strings.hermesClarifySkip
      send.configuration?.title = strings.hermesSendResponse
      notNow.configuration?.title = strings.hermesNotNow
      setUp.configuration?.title = strings.hermesSetUp
      build()
      update()
      refreshButtons()
    }

    /// A LibreChat question's kept answer: its picks or its words, back
    /// where they were.
    private func refill(_ asked: ChatApprovalModel.ClarifyQuestion, with again: ChatApprovalModel.LibreChatAgain) {
      var draft = HermesClarifyDraft()
      if again.choice == "options", let data = again.text.data(using: .utf8),
        let places = try? JSONDecoder().decode([Int].self, from: data)
      {
        let rows = asked.choices.indices.filter { places.contains(Int(asked.choices[$0].value) ?? -1) }
        picked[asked.id] = rows
        draft.choices = rows.map { asked.choices[$0].value }
      } else if again.choice == "answer" {
        draft.text = again.text
      }
      drafts[asked.id] = draft
    }

    /// Empties the secure field and lets the keyboard go: the card shows
    /// another request, or goes.
    func forget() {
      secure.text = ""
      endTyping()
    }

    /// Lets the keyboard go.
    func endTyping() {
      if let editing, editing.isFirstResponder { editing.resignFirstResponder() }
      editing = nil
    }

    // MARK: Drawing

    /// Makes the body for the request shown: a form's questions, or the
    /// secure field.
    private func build() {
      guard let shown, let strings else { return }
      if let builtFor, builtFor.requestId == shown.question.requestId, builtFor.language == strings.localization {
        if case .clarify(let questions) = shown.question.kind { lock(questions, strings: strings) }
        return
      }
      builtFor = (shown.question.requestId, strings.localization)
      endTyping()
      content.arrangedSubviews.forEach { $0.removeFromSuperview() }
      controls = [:]
      sections = [:]
      startedFor = nil
      switch shown.question.kind {
      case .clarify(let questions):
        for question in questions {
          let made = section(question, strings: strings)
          sections[question.id] = made
          content.addArrangedSubview(made)
        }
      case .sudo, .secret:
        content.addArrangedSubview(secure)
      case .mcpSetup:
        break
      }
      setNeedsLayout()
    }

    /// A question locked on another surface since the body was made: its
    /// section alone is made again, read only; the others keep what was
    /// typed into them and the keyboard.
    private func lock(_ questions: [ChatApprovalModel.ClarifyQuestion], strings: ConduitStrings) {
      for question in questions where question.locked {
        guard controls.removeValue(forKey: question.id) != nil, let old = sections[question.id],
          let place = content.arrangedSubviews.firstIndex(of: old)
        else { continue }
        if let editing, editing.isDescendant(of: old) { endTyping() }
        drafts[question.id] = nil
        picked[question.id] = nil
        old.removeFromSuperview()
        let made = section(question, strings: strings)
        sections[question.id] = made
        content.insertArrangedSubview(made, at: place)
        setNeedsLayout()
      }
    }

    /// Puts each control in the state the answers and the sending give it.
    private func update() {
      guard let shown, let strings else { return }
      let deciding = shown.deciding || shown.sent
      secure.isEnabled = !deciding
      for (id, control) in controls {
        let draft = drafts[id] ?? HermesClarifyDraft()
        let active = !deciding && !draft.skipped
        for (row, choice) in control.choices.enumerated() {
          let selected = picked[id]?.contains(row) == true
          choice.button.configuration?.image = UIImage(
            systemName: control.multiSelect
              ? (selected ? "checkmark.square.fill" : "square") : (selected ? "checkmark.circle.fill" : "circle"))
          choice.button.isEnabled = active
          choice.button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
        if (control.field.text ?? "") != draft.text { control.field.text = draft.text }
        control.field.isEnabled = active
        control.field.alpha = draft.skipped ? 0.45 : 1
        control.skip.configuration?.image = UIImage(systemName: draft.skipped ? "checkmark.circle.fill" : "circle")
        control.skip.isEnabled = !deciding
        control.skip.accessibilityTraits = draft.skipped ? [.button, .selected] : .button
        control.skip.accessibilityLabel = strings.hermesClarifySkip
      }
      setNeedsLayout()
    }

    /// One question of a form: its text, then its answer read only when it
    /// is locked, else its choices, its own-words field and Skip.
    private func section(_ question: ChatApprovalModel.ClarifyQuestion, strings: ConduitStrings) -> UIView {
      let stack = UIStackView()
      stack.axis = .vertical
      stack.spacing = 2
      let text = UILabel()
      text.font = .preferredFont(forTextStyle: .body)
      text.adjustsFontForContentSizeCategory = true
      text.numberOfLines = 0
      text.text = question.text
      // A LibreChat question is the card's title already.
      text.isHidden = shown?.question.libreChat != nil
      stack.addArrangedSubview(text)
      if question.locked {
        let answer = UILabel()
        answer.font = .preferredFont(forTextStyle: .footnote)
        answer.adjustsFontForContentSizeCategory = true
        answer.numberOfLines = 0
        answer.textColor = .secondaryLabel
        answer.text = Self.readable(question.lockedAnswer) ?? strings.hermesClarifySkipped
        stack.addArrangedSubview(answer)
        return stack
      }
      let choices = question.choices.enumerated().map { row, choice in
        let button = choiceButton(choice, row: row, of: question, strings: strings)
        stack.addArrangedSubview(button)
        return (value: choice.value, recommended: choice.recommended, button: button)
      }
      let field = makeField(for: question.id)
      field.placeholder = question.choices.isEmpty ? strings.hermesResponse : strings.hermesClarifyOtherAnswer
      field.accessibilityLabel = field.placeholder
      stack.addArrangedSubview(field)
      var skipping = UIButton.Configuration.plain()
      skipping.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      skipping.imagePadding = 6
      skipping.title = strings.hermesClarifySkip
      skipping.baseForegroundColor = .secondaryLabel
      skipping.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      let skipQuestion = UIButton(configuration: skipping)
      skipQuestion.titleLabel?.adjustsFontForContentSizeCategory = true
      skipQuestion.contentHorizontalAlignment = .leading
      skipQuestion.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      skipQuestion.addAction(
        UIAction { [weak self] _ in self?.toggleSkip(question.id) }, for: .primaryActionTriggered)
      skipQuestion.isHidden = shown?.question.libreChat != nil
      stack.addArrangedSubview(skipQuestion)
      controls[question.id] = Controls(
        choices: choices, field: field, skip: skipQuestion, multiSelect: question.multiSelect)
      return stack
    }

    private func choiceButton(
      _ choice: ChatApprovalModel.ClarifyChoice, row: Int, of question: ChatApprovalModel.ClarifyQuestion,
      strings: ConduitStrings
    ) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
      configuration.imagePadding = 10
      configuration.title = choice.label
      configuration.subtitle = choice.recommended ? strings.hermesClarifyRecommended : nil
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .body)
        attributes.foregroundColor = .label
        return attributes
      }
      configuration.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .footnote)
        attributes.foregroundColor = .secondaryLabel
        return attributes
      }
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      let button = UIButton(configuration: configuration)
      button.contentHorizontalAlignment = .leading
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.accessibilityLabel = choice.label
      button.accessibilityValue = choice.recommended ? strings.hermesClarifyRecommended : nil
      let questionId = question.id
      let values = question.choices.map(\.value)
      let multi = question.multiSelect
      button.addAction(
        UIAction { [weak self] _ in self?.toggle(row, of: questionId, values: values, multiSelect: multi) },
        for: .primaryActionTriggered)
      return button
    }

    private func makeField(for questionId: String) -> UITextField {
      let field = UITextField()
      field.font = .preferredFont(forTextStyle: .body)
      field.adjustsFontForContentSizeCategory = true
      field.borderStyle = .roundedRect
      field.returnKeyType = .done
      field.delegate = self
      field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      field.addAction(
        UIAction { [weak self, weak field] _ in self?.typed(field?.text ?? "", in: questionId) }, for: .editingChanged)
      return field
    }

    /// A locked multi-select answer is a JSON array string: its items, one
    /// after another.
    private static func readable(_ answer: String?) -> String? {
      guard let answer, !answer.isEmpty else { return nil }
      if let data = answer.data(using: .utf8), let items = try? JSONDecoder().decode([String].self, from: data) {
        return items.joined(separator: ", ")
      }
      return answer
    }

    private func refreshButtons() {
      guard let shown, let strings else { return }
      let busy = shown.deciding || shown.sent
      var ready = false
      switch shown.question.kind {
      case .clarify(let questions):
        ready = HermesClarifyDraft.ready(questions, drafts)
        let open = questions.filter { !$0.locked }
        let settled = open.filter { (drafts[$0.id] ?? HermesClarifyDraft()).settles(multiSelect: $0.multiSelect) }
        progress.text = strings.hermesClarifyProgress(answered: settled.count, total: open.count)
        progress.isHidden = open.count < 2
        hint.text = strings.hermesClarifyAnswerOrSkip
        hint.isHidden = ready || busy || open.isEmpty
        if let place = shown.question.libreChat?.progress {
          progress.text = strings.libreChatQuestionProgress(current: place.current, total: place.total)
          progress.isHidden = false
        }
        // No Skip on a LibreChat question: nothing to say about it.
        if shown.question.libreChat != nil { hint.isHidden = true }
      case .sudo, .secret:
        ready = !secure.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        progress.isHidden = true
        hint.isHidden = true
      case .mcpSetup:
        progress.isHidden = true
        hint.isHidden = true
      }
      let kind = shown.question.kind
      skip.isHidden = !shown.question.sensitive
      send.isHidden = kind.isSetUp
      notNow.isHidden = !kind.isSetUp
      setUp.isHidden = !kind.isSetUp || !shown.question.canApprove
      for button in [skip, notNow, setUp] { button.isEnabled = !busy }
      send.isEnabled = ready && !busy
      let working = shown.deciding && pressed == shown.question.requestId
      send.configuration?.showsActivityIndicator = working && !kind.isSetUp
      setUp.configuration?.showsActivityIndicator = working && kind.isSetUp
      buttons.refresh()
      setNeedsLayout()
    }

    // MARK: The person's answers

    private func toggle(_ row: Int, of questionId: String, values: [String], multiSelect: Bool) {
      guard shown?.deciding == false else { return }
      var draft = drafts[questionId] ?? HermesClarifyDraft()
      let rows = HermesClarifyDraft.picking(picked[questionId] ?? [], row, multiSelect: multiSelect)
      picked[questionId] = rows
      draft.choices = rows.map { values[$0] }
      if !multiSelect || shown?.question.libreChat != nil {
        // One choice or own words, never both (a LibreChat question takes
        // one or the other, even with several choices).
        draft.text = ""
        if controls[questionId]?.field === editing { endTyping() }
      }
      drafts[questionId] = draft
      update()
      refreshButtons()
    }

    private func typed(_ text: String, in questionId: String) {
      var draft = drafts[questionId] ?? HermesClarifyDraft()
      let multi =
        if case .clarify(let questions) = shown?.question.kind {
          questions.first { $0.id == questionId }?.multiSelect ?? false
        } else { false }
      // Typing replaces a single-select question's choice, and a LibreChat
      // question's choices.
      let libreChat = shown?.question.libreChat != nil
      if HermesClarifyDraft.typingReplacesChoice(text, multiSelect: multi && !libreChat) {
        draft.choices = []
        picked[questionId] = []
      }
      draft.text = text
      drafts[questionId] = draft
      update()
      refreshButtons()
    }

    private func toggleSkip(_ questionId: String) {
      var draft = drafts[questionId] ?? HermesClarifyDraft()
      draft.skipped.toggle()
      if draft.skipped, controls[questionId]?.field === editing { endTyping() }
      drafts[questionId] = draft
      update()
      refreshButtons()
    }

    private func sent() {
      guard let shown, !shown.deciding, !shown.sent else { return }
      switch shown.question.kind {
      case .clarify(let questions):
        guard HermesClarifyDraft.ready(questions, drafts) else { return }
        endTyping()
        pressed = shown.question.requestId
        if shown.question.libreChat != nil, let asked = questions.first {
          let draft = drafts[asked.id] ?? HermesClarifyDraft()
          onLibreChatAnswer?(shown.question.requestId, draft.choices.compactMap { Int($0) }, draft.text)
          return
        }
        onAnswer?(shown.question.requestId, HermesClarifyDraft.answers(questions, drafts), nil)
      case .sudo, .secret:
        let value = secure.secret
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        endTyping()
        pressed = shown.question.requestId
        onAnswer?(shown.question.requestId, [], value)
      case .mcpSetup:
        break
      }
    }

    /// Hermes goes on without a password or secret: an empty value.
    private func skipped() {
      guard let shown, shown.question.sensitive, !shown.deciding, !shown.sent else { return }
      forget()
      pressed = shown.question.requestId
      onAnswer?(shown.question.requestId, [], "")
    }

    private func setUp(_ approved: Bool) {
      guard let shown, shown.question.kind.isSetUp, !shown.deciding, !shown.sent else { return }
      pressed = shown.question.requestId
      onAnswer?(shown.question.requestId, [], approved ? "approve" : "decline")
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      editing = textField
      onTyping?(true)
      setNeedsLayout()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
      if editing === textField { editing = nil }
      onTyping?(false)
      setNeedsLayout()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      if textField === secure {
        sent()
      } else {
        textField.resignFirstResponder()
      }
      return true
    }

    // MARK: Layout

    override func layoutSubviews() {
      super.layoutSubviews()
      guard scrollWindow.bounds.width > 0 else { return }
      // The title and the progress side by side while both fit on one line
      // each; else the progress goes under the title, whole.
      let width = column.bounds.width
      let side =
        progress.isHidden
        || ((title.attributedText?.string ?? "") as NSString).size(withAttributes: [.font: title.font as Any]).width
          .rounded(.up) + headerRow.spacing + progress.intrinsicContentSize.width <= width
      let axis: NSLayoutConstraint.Axis = side ? .horizontal : .vertical
      if headerRow.axis != axis {
        headerRow.axis = axis
        headerRow.alignment = side ? .firstBaseline : .leading
        super.layoutSubviews()
      }
      // As tall as what it holds, as laid out (a wrapped choice measures
      // true only then), and at least two lines of it when the page has no
      // more room above the message box.
      scrollWindow.layoutIfNeeded()
      body.layoutIfNeeded()
      let fits = body.bounds.height
      let least = min(fits, UIFont.preferredFont(forTextStyle: .body).lineHeight * 2)
      if windowHeight.constant != fits || windowAtLeast.constant != least {
        windowHeight.constant = fits
        windowAtLeast.constant = least
        super.layoutSubviews()
        scrollWindow.layoutIfNeeded()
        body.layoutIfNeeded()
      }
      // The question's first part must show whole: the secure field, or a
      // form's first question with its first choice (or its field); an MCP
      // set-up has none. When the room above the buttons cannot hold it and
      // the title, prompt and hint, those scroll in the window with it, so
      // all of it can be read; back above it once there is room. Every size
      // is one that does not depend on where they are now: what the column
      // has, less what stays below, and what each needs at this width.
      let window = scrollWindow.bounds.height
      let must = mustShow()
      if !isHidden, shown != nil {
        let tiers: [UIView] = [headerRow, prompt, scrollWindow, hint]
        let below = column.arrangedSubviews.filter { !$0.isHidden && !tiers.contains($0) }
          .reduce(CGFloat(0)) { $0 + $1.bounds.height + column.spacing }
        let outside = [headerRow, prompt, hint].filter { !$0.isHidden }.reduce(CGFloat(0)) {
          $0 + needed($1, width: width) + column.spacing
        }
        if let wanted = HermesQuestionLayout.inWindow(
          room: Double(column.bounds.height - below), outside: Double(outside), must: Double(must.height)),
          wanted != inWindow
        {
          hold(inWindow: wanted)
          return
        }
      }
      // The field being typed in stays in view as the window shrinks.
      if let editing, editing.isDescendant(of: body) {
        let frame = editing.convert(editing.bounds, to: body)
        let offset = scrollWindow.contentOffset.y
        if frame.maxY > offset + window || frame.minY < offset {
          scrollWindow.contentOffset.y = min(max(0, frame.maxY - window), max(0, fits - window))
        }
        return
      }
      // The window starts with the first part whole, from its top when even
      // it does not fit, but never below the title's first line when the
      // title is in it: a card that arrives says what it is. Set when the
      // window's height, the tier or the request changes, so a person's own
      // scrolling otherwise stays.
      guard let requestId = shown?.question.requestId else { return }
      let now = (inWindow: inWindow, height: window, requestId: requestId)
      guard
        startedFor.map({ $0.inWindow != now.inWindow || $0.height != now.height || $0.requestId != now.requestId })
          ?? true
      else { return }
      startedFor = now
      var start = must.maxY > window ? min(must.minY, must.maxY - window) : 0
      if inWindow { start = min(start, headerRow.convert(headerRow.bounds, to: body).minY) }
      scrollWindow.contentOffset.y = min(max(0, start), max(0, fits - window))
    }

    /// The height `view` needs at `width`, wherever it is now.
    private func needed(_ view: UIView, width: CGFloat) -> CGFloat {
      if let label = view as? UILabel {
        return label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
      }
      return view.systemLayoutSizeFitting(
        CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
      ).height
    }

    /// Where the question's first part is in the window's body: the secure
    /// field, or a form's first open question with its first choice or field.
    private func mustShow() -> CGRect {
      var parts: [UIView] = []
      if !secure.isHidden, secure.isDescendant(of: content) {
        parts = [secure]
      } else if let first = content.arrangedSubviews.first as? UIStackView {
        parts = Array(first.arrangedSubviews.prefix(2))
      }
      let frames = parts.map { $0.convert($0.bounds, to: body) }
      guard let top = frames.map(\.minY).min(), let bottom = frames.map(\.maxY).max() else { return .zero }
      return CGRect(x: 0, y: top, width: body.bounds.width, height: bottom - top)
    }

    /// Puts the title, prompt and hint above the window, or in it.
    private func hold(inWindow: Bool) {
      self.inWindow = inWindow
      startedFor = nil
      for view in [headerRow, prompt, hint] { view.removeFromSuperview() }
      if inWindow {
        body.insertArrangedSubview(headerRow, at: 0)
        body.insertArrangedSubview(prompt, at: 1)
        body.addArrangedSubview(hint)
      } else {
        column.insertArrangedSubview(headerRow, at: 0)
        column.insertArrangedSubview(prompt, at: 1)
        column.insertArrangedSubview(hint, at: 3)
      }
      setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
      buttons.refresh()
      setNeedsLayout()
    }
  }

  extension ChatApprovalModel.Question.Kind {
    fileprivate var isSetUp: Bool {
      if case .mcpSetup = self { return true }
      return false
    }
  }
#endif
