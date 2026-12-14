#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A tool's approval, a confirmation or questions Open WebUI waits on,
  /// above the queue's line, as Flutter's composer shows them: for an
  /// approval, the tool's name (or the server's title), its arguments in
  /// monospace (or the server's words), what went wrong if the last answer
  /// failed, and Deny and Approve (Cancel and Confirm); for questions,
  /// `ChatPromptQuestionsView`. Plain, on the page's own background.
  final class ChatPromptCard: UIView {
    var onDecide: ((String, Bool) -> Void)?
    var onAnswer: ((String, [ChatPromptAnswerItem]) -> Void)?

    private let title = UILabel()
    private let message = UILabel()
    private let scroll = UIScrollView()
    private let problem = UILabel()
    private let refuse = UIButton(configuration: .plain())
    private let approve = UIButton(configuration: .plain())
    private let buttons = UIStackView()
    private let decision = UIStackView()
    private let questions = ChatPromptQuestionsView()
    private var scrollHeight: NSLayoutConstraint!
    private var shownId: String?
    /// What was shown last, drawn again when the text size changes (the
    /// monospace font and the buttons' arrangement do not follow it).
    private var last: (prompt: ChatPromptDto, deciding: Bool, failed: Bool, strings: ConduitStrings)?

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
      for view in [UIView(), refuse, approve] { buttons.addArrangedSubview(view) }
      buttons.spacing = 8
      for view in [title, scroll, problem, buttons] { decision.addArrangedSubview(view) }
      decision.axis = .vertical
      decision.spacing = 4
      questions.onAnswer = { [weak self] id, answers in self?.onAnswer?(id, answers) }
      questions.onDecline = { [weak self] id in self?.onDecide?(id, false) }
      let column = UIStackView(arrangedSubviews: [decision, questions])
      column.axis = .vertical
      column.translatesAutoresizingMaskIntoConstraints = false
      addSubview(column)
      scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
      NSLayoutConstraint.activate([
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

    func show(_ prompt: ChatPromptDto, deciding: Bool, failed: Bool, strings: ConduitStrings) {
      last = (prompt, deciding, failed, strings)
      let asks = prompt.kind == .askUser
      decision.isHidden = asks
      questions.isHidden = !asks
      if asks {
        questions.show(prompt, deciding: deciding, failed: failed, strings: strings)
        return
      }
      let approval = prompt.kind == .toolApproval
      shownId = prompt.id
      // The buttons go under each other at the largest text sizes.
      let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      buttons.axis = large ? .vertical : .horizontal
      buttons.alignment = large ? .leading : .fill
      buttons.arrangedSubviews.first?.isHidden = large
      title.text = prompt.title.isEmpty ? (approval ? strings.hermesApprovalRequired : strings.confirm) : prompt.title
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      message.font =
        approval ? .monospacedSystemFont(ofSize: footnote.pointSize, weight: .regular) : footnote
      message.text = prompt.message
      scroll.isHidden = prompt.message.isEmpty
      problem.text = strings.errorMessage
      problem.isHidden = !failed
      refuse.configuration?.title = approval ? strings.hermesApprovalDenyAction : strings.cancel
      refuse.configuration?.baseForegroundColor = .secondaryLabel
      approve.configuration?.title = approval ? strings.hermesApprovalApproveAction : strings.confirm
      approve.configuration?.showsActivityIndicator = deciding
      for button in [refuse, approve] { button.isEnabled = !deciding }
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      // As tall as its words, up to 240 points or a third of the screen
      // (Flutter's card: the smaller of 240 and 30%), then it scrolls.
      let screen = window?.windowScene?.screen.bounds.height ?? 800
      let fits = message.sizeThatFits(CGSize(width: scroll.bounds.width, height: .greatestFiniteMagnitude)).height
      let height = scroll.isHidden ? 0 : min(fits, min(240, screen * 0.3))
      if scrollHeight.constant != height {
        scrollHeight.constant = height
        super.layoutSubviews()
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory, let last
      else { return }
      show(last.prompt, deciding: last.deciding, failed: last.failed, strings: last.strings)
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
        promptCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      }
      promptCard.onDecide = { [weak self] id, approved in
        guard let prompt = self?.prompt else { return }
        Task { await prompt.decide(id, approved: approved) }
      }
      promptCard.onAnswer = { [weak self] id, answers in
        guard let prompt = self?.prompt else { return }
        Task { await prompt.answer(id, answers) }
      }
      prompt?.onChange = { [weak self] in self?.showPrompt() }
    }

    /// The card while an approval, a confirmation or questions wait in the
    /// chat shown (none in a read-only chat, whose box is not offered). A
    /// prompt the page does not draw steps it aside to Flutter's page, once.
    func showPrompt() {
      guard let prompt else { return }
      switch prompt.takeArrival() {
      case .card(let arrived):
        let approval = arrived.kind == .toolApproval
        let words =
          if let first = arrived.questions.first, arrived.kind == .askUser {
            "\(first.header), \(first.question)"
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
      var shown = false
      if case .card(let waiting) = prompt.shown, !facts.readOnly {
        promptCard.show(waiting, deciding: prompt.deciding != nil, failed: prompt.failed, strings: strings)
        shown = true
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
  }
#endif
