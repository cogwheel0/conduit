#if os(iOS)
  import ConduitStrings
  import UIKit

  /// A Direct connection's MCP tool waiting to run, above the queue's line,
  /// as Flutter's card shows it: "Tool Approval", the server and the tool,
  /// the tool's arguments as the model wrote them (text only, in monospace,
  /// cut when very long), what went wrong (the last answer failed, or an
  /// Always Allow could not be remembered), and Allow Once, Allow for
  /// Session, Always Allow and Deny. What it holds scrolls in a window when
  /// the room is short. The buttons stay below it unless the room cannot show
  /// the title and the server line whole above them; then they scroll with
  /// it, below the arguments and what went wrong, as an MCP form's do.
  final class ChatMcpApprovalView: UIView {
    /// The request and the choice pressed: `allow`, `allowSession`, `deny`.
    var onChoice: ((String, String) -> Void)?
    /// Always Allow pressed for the request: the page asks first.
    var onAlways: ((String) -> Void)?

    private let title = UILabel()
    private let line = UILabel()
    private let arguments = UILabel()
    private let problem = UILabel()
    private let body = UIStackView()
    private let scrollWindow = PromptWindow()
    private let column = UIStackView()
    private let allowOnce = UIButton(configuration: .plain())
    private let allowSession = UIButton(configuration: .plain())
    private let always = UIButton(configuration: .plain())
    private let deny = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([allowOnce, allowSession, always, deny])
    private var windowHeight: NSLayoutConstraint!
    private var windowAtLeast: NSLayoutConstraint!
    /// The buttons scroll in the window, after the arguments.
    private var buttonsInWindow = false
    private var shown:
      (
        mcp: ChatApprovalModel.McpApproval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
        strings: ConduitStrings
      )?
    /// The choice pressed for the request shown, whose button shows it
    /// working while the answer is out.
    private var pressed: (requestId: String, choice: String)?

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
      for view in [title, line, arguments] { body.addArrangedSubview(view) }
      body.setCustomSpacing(8, after: line)
      scrollWindow.addSubview(body)
      // The keyboard can resize the page's stack without this view's own
      // layout running: the window says when its height changes.
      scrollWindow.onHeight = { [weak self] in self?.setNeedsLayout() }
      for (button, choice) in [(allowOnce, "allow"), (allowSession, "allowSession"), (deny, "deny")] {
        button.addAction(UIAction { [weak self] _ in self?.chose(choice) }, for: .primaryActionTriggered)
      }
      always.addAction(UIAction { [weak self] _ in self?.askedAlways() }, for: .primaryActionTriggered)
      for button in [allowOnce, allowSession, always, deny] {
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      deny.configuration?.baseForegroundColor = .secondaryLabel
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

    func show(
      _ mcp: ChatApprovalModel.McpApproval, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      strings: ConduitStrings
    ) {
      if shown?.mcp.requestId != mcp.requestId { scrollWindow.contentOffset = .zero }
      shown = (mcp, deciding, failed, refusal, strings)
      title.text = strings.directMcpApprovalTitle
      line.text = "\(mcp.serverName) · \(mcp.toolName)"
      // Text only, as the model wrote it: nothing in it is a link or markup.
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      arguments.font = .monospacedSystemFont(ofSize: footnote.pointSize, weight: .regular)
      arguments.text = mcp.shownArguments
      arguments.isHidden = mcp.arguments.isEmpty
      problem.text = failed ? refusal?.words(strings) ?? strings.errorMessage : strings.directMcpApprovalSaveFailed
      problem.isHidden = !(failed || mcp.saveFailed)
      allowOnce.configuration?.title = strings.directMcpApprovalAllowOnce
      allowSession.configuration?.title = strings.directMcpApprovalAllowSession
      always.configuration?.title = strings.directMcpApprovalAllowAlways
      deny.configuration?.title = strings.directMcpApprovalDeny
      for (button, choice) in [
        (allowOnce, "allow"), (allowSession, "allowSession"), (always, "allowAlways"), (deny, "deny"),
      ] {
        button.isEnabled = !deciding
        button.configuration?.showsActivityIndicator =
          deciding && pressed?.requestId == mcp.requestId && pressed?.choice == choice
      }
      buttons.refresh()
      setNeedsLayout()
    }

    private func chose(_ choice: String) {
      guard let shown, !shown.deciding else { return }
      pressed = (shown.mcp.requestId, choice)
      onChoice?(shown.mcp.requestId, choice)
    }

    private func askedAlways() {
      guard let shown, !shown.deciding else { return }
      pressed = (shown.mcp.requestId, "allowAlways")
      onAlways?(shown.mcp.requestId)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard scrollWindow.bounds.width > 0 else { return }
      // As tall as what it holds, as laid out, and at least two lines of it
      // when the page has no more room above the message box.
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
      // above them cannot show the title and the server line whole: decided
      // from sizes that do not depend on where they are now (the room the
      // column has; the height each needs at this width).
      guard !isHidden, shown != nil else { return }
      let width = column.bounds.width
      let unbounded = CGSize(width: width, height: .greatestFiniteMagnitude)
      let problemHeight = problem.isHidden ? 0 : problem.sizeThatFits(unbounded).height + column.spacing
      let firstRow = title.sizeThatFits(unbounded).height + body.spacing + line.sizeThatFits(unbounded).height
      // The rows the buttons need at this width, packed now, never as the
      // column squeezes them.
      buttons.layoutIfNeeded()
      let rows = buttons.systemLayoutSizeFitting(
        CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
      ).height
      if rows > 0, let wanted = HermesQuestionLayout.inWindow(
        room: Double(column.bounds.height), outside: Double(problemHeight + rows + column.spacing),
        must: Double(firstRow)),
        wanted != buttonsInWindow
      {
        buttonsInWindow = wanted
        // What went wrong goes with the buttons, just above them: at the
        // largest sizes it alone can be taller than the room.
        problem.removeFromSuperview()
        buttons.removeFromSuperview()
        if wanted {
          body.addArrangedSubview(problem)
          body.addArrangedSubview(buttons)
          body.setCustomSpacing(8, after: arguments)
          // The buttons are below, out of sight: the window says it scrolls.
          DispatchQueue.main.async { [weak self] in self?.scrollWindow.flashScrollIndicators() }
        } else {
          column.addArrangedSubview(problem)
          column.addArrangedSubview(buttons)
        }
        setNeedsLayout()
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory, let shown
      else { return }
      show(shown.mcp, deciding: shown.deciding, failed: shown.failed, refusal: shown.refusal, strings: shown.strings)
    }
  }
#endif
