#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A Hermes approval above the queue's line, as Flutter's card shows it:
  /// "Approval Required", what Hermes wants to do, a paid tool's price and
  /// the chat's spend (and a warning past the spend limit), what went wrong
  /// if the last answer failed, and the choices Hermes offers (Allow Once,
  /// Allow for Session, Always Allow, Deny). A folder or a site says it as
  /// one: its access, Allow Until the Sandbox Is Off for `once`, and what
  /// Always Allow saves. Plain, in the prompt card's
  /// language; the summary and cost scroll in a window when the room is
  /// short, with the choices always below.
  final class ChatHermesApprovalView: UIView {
    var onChoice: ((String, String) -> Void)?

    private let title = UILabel()
    private let summary = UILabel()
    private let access = UILabel()
    private let alwaysNote = UILabel()
    private let price = UILabel()
    private let spend = UILabel()
    private let overLimit = UILabel()
    private let body = UIStackView()
    private let scrollWindow = PromptWindow()
    private let problem = UILabel()
    private let column = UIStackView()
    private var buttons: PromptButtons?
    private var windowHeight: NSLayoutConstraint!
    private var windowAtLeast: NSLayoutConstraint!
    /// The buttons made, in the language they were.
    private var made: (buttons: [ChatApprovalModel.Button], language: String?, kind: String?)?
    /// One button a choice.
    private var choiceButtons: [(choice: String, button: UIButton)] = []
    /// The choice pressed for the request shown, whose button shows it
    /// working while the answer is out.
    private var pressed: (requestId: String, choice: String)?
    private var shown:
      (
        approval: ChatApprovalModel.Approval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
        strings: ConduitStrings
      )?

    override init(frame: CGRect) {
      super.init(frame: frame)
      title.font = .preferredFont(forTextStyle: .headline)
      title.adjustsFontForContentSizeCategory = true
      title.numberOfLines = 0
      title.accessibilityTraits = .header
      for label in [summary, access, alwaysNote, price, spend, overLimit, problem] {
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
      }
      for label in [summary, access, alwaysNote] { label.textColor = .secondaryLabel }
      price.textColor = .label
      overLimit.textColor = .systemOrange
      problem.textColor = .systemRed
      body.axis = .vertical
      body.spacing = 4
      body.translatesAutoresizingMaskIntoConstraints = false
      for view in [summary, access, alwaysNote, price, spend, overLimit] { body.addArrangedSubview(view) }
      scrollWindow.addSubview(body)
      // The keyboard can resize the page's stack without this view's own
      // layout running: the window says when its height changes.
      scrollWindow.onHeight = { [weak self] in self?.setNeedsLayout() }
      column.axis = .vertical
      column.spacing = 4
      column.translatesAutoresizingMaskIntoConstraints = false
      for view in [title, scrollWindow, problem] { column.addArrangedSubview(view) }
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

    func show(
      _ approval: ChatApprovalModel.Approval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      strings: ConduitStrings
    ) {
      if shown?.approval.requestId != approval.requestId { scrollWindow.contentOffset = .zero }
      shown = (approval, deciding, failed, refusal, strings)
      title.text = strings.hermesApprovalRequired
      summary.text = approval.summary.isEmpty ? strings.hermesApprovalFallback : approval.summary
      access.text =
        switch approval.access {
        case "read": strings.hermesApprovalAccessReadOnly
        case "read_write": strings.hermesApprovalAccessReadWrite
        default: nil
        }
      access.isHidden = access.text == nil
      // A sandbox's folder or site: Always Allow saves it for good.
      alwaysNote.text =
        approval.kind == nil || !approval.answers.contains("always")
        ? nil
        : approval.kind == "network" ? strings.hermesApprovalAlwaysSiteNote : strings.hermesApprovalAlwaysFolderNote
      alwaysNote.isHidden = alwaysNote.text == nil
      let cost = approval.cost
      if let cost, let amount = cost.price {
        let words = [cost.approximate ? "≈ \(amount)" : amount, cost.note].compactMap { $0 }
        price.text = words.joined(separator: " · ")
        price.accessibilityLabel = strings.hermesApprovalCost(cost: [amount, cost.note].compactMap { $0 }.joined(separator: ", "))
        price.isHidden = false
      } else {
        price.isHidden = true
      }
      let spent: String? =
        switch (cost?.spent, cost?.limit) {
        case (let spent?, let limit?): strings.hermesApprovalSpentOfLimit(spent: spent, limit: limit)
        case (let spent?, nil): strings.hermesApprovalSpent(spent: spent)
        case (nil, let limit?): strings.hermesApprovalSpendLimit(limit: limit)
        case (nil, nil): nil
        }
      spend.text = spent.map { words in cost?.server.map { "\(words) · \($0)" } ?? words }
      spend.isHidden = spent == nil
      spend.textColor = cost?.overLimit == true ? .systemOrange : .secondaryLabel
      overLimit.text = strings.hermesApprovalOverLimit
      overLimit.isHidden = cost?.overLimit != true
      problem.text = refusal?.words(strings) ?? strings.errorMessage
      problem.isHidden = !failed
      makeButtons(approval.buttons, kind: approval.kind, strings: strings)
      for (choice, button) in choiceButtons {
        button.isEnabled = !deciding
        button.configuration?.showsActivityIndicator =
          deciding && pressed?.requestId == approval.requestId && pressed?.choice == choice
      }
      buttons?.refresh()
      setNeedsLayout()
    }

    /// One button a choice, in Hermes's order (Approve and Deny when none
    /// was offered); Deny in the secondary colour.
    private func makeButtons(_ offered: [ChatApprovalModel.Button], kind: String?, strings: ConduitStrings) {
      guard made.map({ $0.buttons != offered || $0.language != strings.localization || $0.kind != kind }) ?? true
      else { return }
      made = (offered, strings.localization, kind)
      buttons?.removeFromSuperview()
      choiceButtons = offered.map { offer in
        let button = UIButton(configuration: .plain())
        button.configuration?.title =
          switch offer {
          case .approve: strings.hermesApprovalApproveAction
          // A folder or site is allowed until the sandbox is switched off.
          case .allowOnce: kind == nil ? strings.hermesApprovalAllowOnce : strings.hermesApprovalAllowUntilSandboxOff
          case .allowSession: strings.hermesApprovalAllowSession
          case .alwaysAllow: strings.hermesApprovalAlwaysAllow
          case .deny: strings.hermesApprovalDenyAction
          }
        if offer == .deny { button.configuration?.baseForegroundColor = .secondaryLabel }
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let choice = offer.choice
        button.addAction(UIAction { [weak self] _ in self?.chose(choice) }, for: .primaryActionTriggered)
        return (choice, button)
      }
      let rows = PromptButtons(choiceButtons.map(\.button))
      buttons = rows
      column.addArrangedSubview(rows)
    }

    private func chose(_ choice: String) {
      guard let shown, !shown.deciding else { return }
      pressed = (shown.approval.requestId, choice)
      onChoice?(shown.approval.requestId, choice)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard scrollWindow.bounds.width > 0 else { return }
      // As tall as what it holds, as laid out, and at least two lines of it
      // when the page has no more room above the message box.
      scrollWindow.layoutIfNeeded()
      body.layoutIfNeeded()
      let fits = body.bounds.height
      let least = min(fits, summary.font.lineHeight * 2)
      if windowHeight.constant != fits || windowAtLeast.constant != least {
        windowHeight.constant = fits
        windowAtLeast.constant = least
        super.layoutSubviews()
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory, let shown
      else { return }
      show(
        shown.approval, deciding: shown.deciding, failed: shown.failed, refusal: shown.refusal, strings: shown.strings)
    }
  }
#endif
