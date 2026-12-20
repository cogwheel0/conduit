import Foundation

/// Where an MCP form card's heading and the server's words sit when the room
/// is short: above the window with the fields (`fields`), the words in the
/// window (`message`), or both in it (`all`); and, when even then the window
/// cannot show one whole row of the form, the line and the buttons too,
/// below the fields (`buttons`). Decided from sizes alone, never from where they sit
/// now, so the same sizes always give the same answer and the card settles.
enum PromptFormTiers {
  enum Tier: CaseIterable, Equatable { case fields, message, all, buttons }

  /// `room`: the height the card leaves the heading, the words and the window
  /// together above the line and the buttons, however they all sit now.
  /// `heading`, `message`: their heights at the card's width, `message` 0
  /// when there are none. `must`: what the window must show whole (the
  /// first field, or the one typed in). `gap`: the column's spacing.
  /// `wholeRow`: the least the window must show whole before the line and
  /// the buttons join it (the field typed in, or at rest the first field
  /// from its title to its first control); 0 for none. Nil when there is
  /// nothing to decide from: nothing laid out yet.
  static func tier(
    room: Double, heading: Double, message: Double, must: Double, gap: Double, wholeRow: Double = 0
  ) -> Tier? {
    guard room > 0, heading > 0, message >= 0, must >= 0, gap >= 0 else { return nil }
    let words = message > 0 ? message + gap : 0
    if room + 0.5 >= heading + gap + words + must { return .fields }
    if room + 0.5 >= heading + gap + must { return .message }
    if wholeRow > 0 && room + 0.5 < wholeRow { return .buttons }
    return .all
  }

  /// Where the window starts so `target` (its top and bottom in the window's
  /// content) is whole in view: no further than needed, its top first when it
  /// is taller than the window, and never past the content's ends. With no
  /// target, at the top.
  static func start(target: ClosedRange<Double>?, window: Double, content: Double) -> Double {
    var start = 0.0
    if let target, target.upperBound > window {
      start = min(target.lowerBound, target.upperBound - window)
    }
    return min(max(0, start), max(0, content - window))
  }

  /// Lets the tier change at most once a layout cycle, so a layout can never
  /// keep moving the heading back and forth, and keeps a change it held back
  /// so the card lays out once more as soon as the cycle ends: one cycle can
  /// bring the tap on a field and the keyboard both.
  struct Gate: Equatable {
    private(set) var tier = Tier.fields
    private var changed = false
    private var heldBack = false

    /// The tier to move to now, or nil to stay where it is.
    mutating func offer(_ wanted: Tier?) -> Tier? {
      guard let wanted, wanted != tier else { return nil }
      guard !changed else {
        heldBack = true
        return nil
      }
      changed = true
      tier = wanted
      return wanted
    }

    /// The layout cycle ended: whether the card must lay out again for a
    /// change held back in it.
    mutating func cycleEnded() -> Bool {
      defer {
        changed = false
        heldBack = false
      }
      return heldBack
    }
  }
}

#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// An MCP server's form above the queue's line, as Flutter's card asks it:
  /// the server's name (or "Request for input") and its words; the fields,
  /// each with its title, "required" where it applies and its description; a
  /// line under them for a field that failed, a failure, a link that did not
  /// open, or "Reconnecting…" while the form waits to be sent again; and
  /// Cancel, Decline and Submit. A link-mode form shows its whole address and
  /// Open in Browser instead of fields; one Conduit can't show says so, with
  /// Cancel and Decline only. Words typed and choices picked follow
  /// `ElicitationDraft`; nothing is checked here (the services name the
  /// first field that fails).
  final class ChatPromptFormView: UIView, UITextFieldDelegate {
    var onElicit: ((String, ChatElicitationAction, [ChatElicitationValueDto]) -> Void)?
    /// Opens a link-mode form's page; told whether the page showed it.
    var onOpenLink: ((URL, @escaping (Bool) -> Void) -> Void)?
    /// A field took the keyboard (true) or let it go (false): the page gives
    /// the card the message box's room meanwhile.
    var onTyping: ((Bool) -> Void)?

    /// A field has the keyboard.
    var typing: Bool { activeField != nil }

    /// Lets the keyboard go (the card is going away, or the form paused).
    func endTyping() { activeField?.resignFirstResponder() }

    private let heading = UILabel()
    private let message = UILabel()
    private let scroll = PromptWindow()
    private let body = UIStackView()
    private let divider = UIView()
    private let line = UILabel()
    private let cancel = UIButton(configuration: .plain())
    private let decline = UIButton(configuration: .plain())
    private let submit = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([cancel, decline, submit])
    private let column = UIStackView()
    private var scrollHeight: NSLayoutConstraint!

    /// What gives way when the room is short: first the fields scroll; then
    /// the server's words scroll with them, so the window keeps one whole
    /// field; then the heading too, with the line and buttons always below.
    private typealias Tier = PromptFormTiers.Tier
    private var gate = PromptFormTiers.Gate()
    private var tier: Tier { gate.tier }
    private var lookingAgain = false
    private var startedFor: (tier: Tier, height: CGFloat, activeField: String?)?

    private var prompt: ChatPromptDto?
    /// The arrival shown (`ChatPromptModel.arrival`): a new one starts a
    /// fresh draft.
    private var arrival = 0
    private var draft = ElicitationDraft([])
    private var strings: ConduitStrings?
    private var deciding = false
    private var reconnecting = false
    private var failed = false
    private var refusal: AlwaysRefusal?
    private var invalidField: String?
    private var linkFailed = false
    private var opening = false
    private var activeField: UITextField?
    private var activeName: String?
    /// Each field's block, by name, in order.
    private var blocks: [(name: String, view: UIView)] = []
    private var textFields: [(name: String, field: UITextField)] = []
    private var rows: [(name: String, index: Int, check: Bool, button: UIButton)] = []
    private var dates: [String: ElicitationDateField] = [:]

    override init(frame: CGRect) {
      super.init(frame: frame)
      heading.font = .preferredFont(forTextStyle: .headline)
      heading.adjustsFontForContentSizeCategory = true
      heading.numberOfLines = 0
      heading.accessibilityTraits = .header
      message.font = .preferredFont(forTextStyle: .footnote)
      message.adjustsFontForContentSizeCategory = true
      message.numberOfLines = 0
      message.textColor = .secondaryLabel
      for label in [heading, message] {
        label.setContentCompressionResistancePriority(UILayoutPriority(760), for: .vertical)
      }
      body.axis = .vertical
      body.spacing = 12
      body.translatesAutoresizingMaskIntoConstraints = false
      scroll.addSubview(body)
      scroll.keyboardDismissMode = .interactive
      // The keyboard moves the page's stack inside UIKit's own animation,
      // which sets this window's frame without this view's layout running.
      scroll.onHeight = { [weak self] in self?.setNeedsLayout() }
      divider.backgroundColor = .separator
      line.font = .preferredFont(forTextStyle: .footnote)
      line.adjustsFontForContentSizeCategory = true
      line.numberOfLines = 0
      for button in [cancel, decline, submit] {
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      cancel.addAction(UIAction { [weak self] _ in self?.answer(.cancel) }, for: .primaryActionTriggered)
      decline.addAction(UIAction { [weak self] _ in self?.answer(.decline) }, for: .primaryActionTriggered)
      submit.addAction(UIAction { [weak self] _ in self?.submitted() }, for: .primaryActionTriggered)
      for view in [heading, message, scroll, divider, line, buttons] { column.addArrangedSubview(view) }
      column.axis = .vertical
      column.spacing = 4
      column.setCustomSpacing(8, after: scroll)
      column.translatesAutoresizingMaskIntoConstraints = false
      addSubview(column)
      scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
      scrollHeight.priority = UILayoutPriority(700)
      NSLayoutConstraint.activate([
        column.leadingAnchor.constraint(equalTo: leadingAnchor),
        column.trailingAnchor.constraint(equalTo: trailingAnchor),
        column.topAnchor.constraint(equalTo: topAnchor),
        column.bottomAnchor.constraint(equalTo: bottomAnchor),
        body.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        body.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        body.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor),
        body.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor),
        divider.heightAnchor.constraint(equalToConstant: 1 / max(1, UIScreen.main.scale)),
        scrollHeight,
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(
      _ prompt: ChatPromptDto, arrival: Int, deciding: Bool, failed: Bool, refusal: AlwaysRefusal?,
      invalidField: String?, strings: ConduitStrings
    ) {
      let fresh = prompt.id != self.prompt?.id || arrival != self.arrival
      self.arrival = arrival
      let paused = prompt.reconnecting && !reconnecting && !fresh
      self.prompt = prompt
      self.strings = strings
      self.deciding = deciding
      self.failed = failed
      self.refusal = refusal
      self.invalidField = invalidField
      reconnecting = prompt.reconnecting
      if fresh {
        endTyping()
        draft = ElicitationDraft(prompt.elicitation?.fields ?? [])
        linkFailed = false
        opening = false
        build()
      }
      // The form went quiet: the keyboard goes, and what was typed stays.
      if reconnecting { endTyping() }
      if paused { UIAccessibility.post(notification: .announcement, argument: strings.computerReconnecting) }
      refresh()
    }

    // MARK: Building

    private func build() {
      guard let prompt, let strings else { return }
      heading.text = prompt.title.isEmpty ? strings.openWebUiElicitationTitle : prompt.title
      message.text = prompt.message
      message.isHidden = prompt.message.isEmpty
      // The heading and the words stay where the tier has them, in the
      // window or above it; only the last form's content goes.
      body.arrangedSubviews.filter { !placed.contains($0) }.forEach { $0.removeFromSuperview() }
      blocks = []
      textFields = []
      rows = []
      dates = [:]
      startedFor = nil
      let form = prompt.elicitation
      if let address = form?.url {
        body.addArrangedSubview(linkBlock(address, strings))
      } else if form?.supported != true {
        body.addArrangedSubview(note(strings.openWebUiElicitationUnsupported))
      } else {
        for field in form?.fields ?? [] {
          let block = fieldBlock(field, strings)
          blocks.append((field.name, block))
          body.addArrangedSubview(block)
        }
        let texts = textFields.map(\.field)
        for (index, field) in texts.enumerated() {
          field.returnKeyType = index == texts.count - 1 ? .done : .next
        }
      }
      cancel.configuration?.title = strings.cancel
      cancel.configuration?.baseForegroundColor = .secondaryLabel
      decline.configuration?.title = strings.openWebUiElicitationDecline
      decline.configuration?.baseForegroundColor = .secondaryLabel
      submit.configuration?.title = form?.url == nil ? strings.openWebUiPromptSubmit : strings.terminalOpenInBrowserAction
      submit.isHidden = form?.url == nil && form?.supported != true
      buttons.refresh()
      // The new content went in after whatever the tier had in the window:
      // put the heading, the words, the line and the buttons back where the
      // tier keeps them, around it.
      hold(tier)
    }

    private func note(_ text: String) -> UILabel {
      let label = UILabel()
      label.font = .preferredFont(forTextStyle: .body)
      label.adjustsFontForContentSizeCategory = true
      label.numberOfLines = 0
      label.text = text
      return label
    }

    /// A link-mode form: the hint and the whole address, as plain text that
    /// is not a link (only Open in Browser opens it).
    private func linkBlock(_ address: String, _ strings: ConduitStrings) -> UIView {
      let hint = note(strings.openWebUiElicitationOpenLinkHint)
      hint.font = .preferredFont(forTextStyle: .footnote)
      hint.textColor = .secondaryLabel
      let url = note(address)
      url.font = .preferredFont(forTextStyle: .footnote)
      url.lineBreakMode = .byCharWrapping
      let stack = UIStackView(arrangedSubviews: [hint, url])
      stack.axis = .vertical
      stack.spacing = 2
      return stack
    }

    private func fieldBlock(_ field: ChatElicitationFieldDto, _ strings: ConduitStrings) -> UIView {
      let title = UILabel()
      title.font = .preferredFont(forTextStyle: .subheadline)
      title.adjustsFontForContentSizeCategory = true
      title.numberOfLines = 0
      let named = NSMutableAttributedString(string: field.title, attributes: [.foregroundColor: UIColor.label])
      if field.required {
        named.append(
          NSAttributedString(
            string: " · \(strings.workspaceValveRequired)", attributes: [.foregroundColor: UIColor.secondaryLabel]))
      }
      title.attributedText = named
      title.isAccessibilityElement = false
      let stack = UIStackView(arrangedSubviews: [title])
      stack.axis = .vertical
      stack.spacing = 4
      if !field.description.isEmpty {
        let description = note(field.description)
        description.font = .preferredFont(forTextStyle: .footnote)
        description.textColor = .secondaryLabel
        // Read once, as its own text after the field's name and before its
        // control, whatever kind of field it is (as the question card reads
        // its question).
        stack.addArrangedSubview(description)
      }
      let spoken = field.required ? "\(field.title), \(strings.workspaceValveRequired)" : field.title
      switch (field.kind, field.format) {
      case (.text, .date), (.text, .dateTime):
        let picker = ElicitationDateField(field: field, strings: strings)
        picker.text = draft.isWritten(field.name) ? draft.text(field.name) : nil
        picker.onChange = { [weak self] text in self?.dated(field.name, text) }
        picker.accessibilityLabel = spoken
        dates[field.name] = picker
        stack.addArrangedSubview(picker)
      case (.text, _), (.number, _):
        let input = UITextField()
        input.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true
        input.borderStyle = .roundedRect
        input.text = draft.text(field.name)
        input.delegate = self
        input.accessibilityLabel = spoken
        input.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        switch (field.kind, field.format) {
        case (.number, _):
          input.keyboardType = .numbersAndPunctuation
        case (_, .email):
          input.keyboardType = .emailAddress
          input.autocapitalizationType = .none
          input.autocorrectionType = .no
        case (_, .uri):
          input.keyboardType = .URL
          input.autocapitalizationType = .none
          input.autocorrectionType = .no
        default:
          input.keyboardType = .default
        }
        input.addAction(
          UIAction { [weak self, weak input] _ in self?.typed(field.name, input?.text ?? "") }, for: .editingChanged)
        textFields.append((field.name, input))
        stack.addArrangedSubview(input)
      case (.boolean, _):
        for (index, label) in [strings.openWebUiElicitationYes, strings.openWebUiElicitationNo].enumerated() {
          stack.addArrangedSubview(row(field.name, index, label, check: false))
        }
      case (.choice, _), (.choices, _):
        for (index, label) in field.options.enumerated() {
          stack.addArrangedSubview(row(field.name, index, label, check: field.kind == .choices))
        }
      default:
        break
      }
      stack.accessibilityContainerType = .semanticGroup
      stack.accessibilityLabel = spoken
      return stack
    }

    private func row(_ name: String, _ index: Int, _ label: String, check: Bool) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
      configuration.imagePadding = 10
      configuration.title = label
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .body)
        attributes.foregroundColor = .label
        return attributes
      }
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      let button = UIButton(configuration: configuration)
      button.contentHorizontalAlignment = .leading
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.accessibilityLabel = label
      button.addAction(UIAction { [weak self] _ in self?.picked(name, index) }, for: .primaryActionTriggered)
      rows.append((name, index, check, button))
      return button
    }

    // MARK: State

    /// What changes without the fields being built again: each row's mark,
    /// what can be pressed, and the line.
    private func refresh() {
      guard let prompt, let strings else { return }
      let quiet = deciding || reconnecting
      for row in rows {
        let field = prompt.elicitation?.fields.first { $0.name == row.name }
        let selected =
          field?.kind == .boolean
          ? draft.boolean(row.name) == (row.index == 0) : draft.choices(row.name).contains(row.index)
        row.button.configuration?.image = UIImage(
          systemName: row.check
            ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
        row.button.isEnabled = !quiet
        if row.check, #available(iOS 17.0, *) {
          row.button.accessibilityTraits = selected ? [.toggleButton, .selected] : .toggleButton
        } else {
          row.button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
      }
      for (_, field) in textFields {
        field.isEnabled = !quiet
        field.textColor = reconnecting ? .secondaryLabel : .label
      }
      for date in dates.values { date.isEnabled = !quiet }
      for button in [cancel, decline, submit] { button.isEnabled = !quiet && !opening }
      submit.configuration?.showsActivityIndicator = deciding || opening
      let shown = lineText(prompt, strings)
      let before = line.text
      line.text = shown?.text
      line.textColor = shown?.problem == false ? .secondaryLabel : .systemRed
      line.isHidden = shown == nil
      if let words = shown?.text, words != before, !reconnecting {
        UIAccessibility.post(notification: .announcement, argument: words)
      }
      setNeedsLayout()
    }

    private func lineText(_ prompt: ChatPromptDto, _ strings: ConduitStrings) -> (text: String, problem: Bool)? {
      if reconnecting { return (strings.computerReconnecting, false) }
      if let invalidField {
        let title = prompt.elicitation?.fields.first { $0.name == invalidField }?.title ?? invalidField
        return (strings.openWebUiElicitationInvalidValue(field: title), true)
      }
      if linkFailed { return (strings.openWebUiElicitationOpenLinkFailed, true) }
      if failed { return (refusal?.words(strings) ?? strings.errorMessage, true) }
      return nil
    }

    private func typed(_ name: String, _ text: String) { draft.type(name, text) }

    private func dated(_ name: String, _ text: String?) {
      if let text { draft.type(name, text) } else { draft.clear(name) }
      setNeedsLayout()
    }

    private func picked(_ name: String, _ index: Int) {
      guard let field = prompt?.elicitation?.fields.first(where: { $0.name == name }) else { return }
      if field.kind == .boolean { draft.pickBoolean(name, index == 0) } else { draft.pick(name, index) }
      refresh()
    }

    private func answer(_ action: ChatElicitationAction) {
      guard let id = prompt?.id, !reconnecting else { return }
      endTyping()
      onElicit?(id, action, [])
    }

    private func submitted() {
      guard let prompt, !reconnecting else { return }
      endTyping()
      if let address = prompt.elicitation?.url {
        open(address, prompt.id)
        return
      }
      onElicit?(prompt.id, .accept, draft.values)
    }

    /// Opens the page only on the button, only http or https with a host,
    /// and tells the server only once the page showed it.
    private func open(_ address: String, _ id: String) {
      guard !opening else { return }
      guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
        url.host?.isEmpty == false, let onOpenLink
      else {
        linkFailed = true
        refresh()
        return
      }
      opening = true
      linkFailed = false
      refresh()
      onOpenLink(url) { [weak self] opened in
        guard let self else { return }
        self.opening = false
        // Another form, or none, by now: nothing for this one.
        guard self.prompt?.id == id else { return }
        if opened {
          self.onElicit?(id, .accept, [])
        } else {
          self.linkFailed = true
        }
        self.refresh()
      }
    }

    // MARK: Keyboard

    func textFieldDidBeginEditing(_ textField: UITextField) {
      activeField = textField
      activeName = textFields.first { $0.field === textField }?.name
      onTyping?(true)
      setNeedsLayout()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
      guard activeField === textField else { return }
      activeField = nil
      activeName = nil
      // Moving to the next field ends this one first: the message box comes
      // back only if no field took the keyboard meanwhile.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.activeField == nil else { return }
        self.onTyping?(false)
        self.setNeedsLayout()
      }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      let all = textFields.map(\.field)
      if let at = all.firstIndex(where: { $0 === textField }), at + 1 < all.count {
        all[at + 1].becomeFirstResponder()
      } else {
        textField.resignFirstResponder()
      }
      return false
    }

    // MARK: Layout

    override func layoutSubviews() {
      super.layoutSubviews()
      let width = scroll.bounds.width
      guard width > 0 else { return }
      // Sizes as laid out: a row's wrapped title measures true only then.
      scroll.layoutIfNeeded()
      body.layoutIfNeeded()
      let fits = body.bounds.height
      if scrollHeight.constant != fits {
        // The card changes height with it: the room is measured once it has
        // its new size, on the next look.
        scrollHeight.constant = fits
        super.layoutSubviews()
        lookAgain()
        return
      }
      // Nothing to place while hidden, before a form is shown, or before the
      // card has a size.
      guard !isHidden, prompt != nil, column.bounds.height > 0 else { return }
      // The room as laid out now: the buttons settle their rows first (at
      // the largest sizes they take three, and the window what is left),
      // then the column places everything around them.
      buttons.layoutIfNeeded()
      column.layoutIfNeeded()
      let gap = column.spacing
      let unbounded = CGSize(width: width, height: .greatestFiniteMagnitude)
      let messageShown = !(message.text ?? "").isEmpty
      // What the window must hold whole: the text field typed in (not its
      // title, which may scroll away first), else the first field.
      let typedIn = activeField.flatMap { $0.isHidden ? nil : $0 }
      let first = body.arrangedSubviews.first { !placed.contains($0) }
      // What sits below the window as the column lays it out, measured
      // wherever it sits now (in the window, in the last step).
      let below =
        column.customSpacing(after: scroll) + divider.bounds.height + gap
        + (line.isHidden ? 0 : line.sizeThatFits(unbounded).height + gap) + buttons.bounds.height
      let wanted = PromptFormTiers.tier(
        room: column.bounds.height - below,
        heading: heading.sizeThatFits(unbounded).height,
        message: messageShown ? message.sizeThatFits(unbounded).height : 0,
        must: min(fits, (typedIn ?? first)?.bounds.height ?? fits),
        gap: gap,
        wholeRow: Double(typedIn?.bounds.height ?? first.map(firstRow) ?? 0))
      if let next = gate.offer(wanted) {
        DispatchQueue.main.async { [weak self] in
          guard let self, self.gate.cycleEnded() else { return }
          self.setNeedsLayout()
        }
        hold(next)
        lookAgain()
        return
      }
      let window = scroll.bounds.height
      let now = (tier: tier, height: window, activeField: activeName)
      guard
        startedFor.map({ $0.tier != now.tier || $0.height != now.height || $0.activeField != now.activeField }) ?? true
      else { return }
      startedFor = now
      let target = (typedIn ?? (tier != .fields ? first : nil)).map { view in
        let frame = view.convert(view.bounds, to: body)
        return Double(frame.minY)...Double(frame.maxY)
      }
      scroll.contentOffset.y = PromptFormTiers.start(target: target, window: window, content: fits)
    }

    /// Lays the card out once more on the next turn of the run loop: a
    /// request made from inside its own layout does not outlive that pass.
    private func lookAgain() {
      guard !lookingAgain else { return }
      lookingAgain = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.lookingAgain = false
        self.setNeedsLayout()
      }
    }

    /// The first row a person can answer in `content`: a field's title, its
    /// description and its first control, the top of the block down; other
    /// content (a link, the can't-show line) whole.
    private func firstRow(_ content: UIView) -> CGFloat {
      guard let block = content as? UIStackView,
        let control = block.arrangedSubviews.first(where: { !($0 is UILabel) && !$0.isHidden })
      else { return content.bounds.height }
      return control.frame.maxY
    }

    /// The views a tier moves between the column and the window, which a
    /// new form leaves where they are.
    private var placed: [UIView] { [heading, message, divider, line, buttons] }

    private func hold(_ tier: Tier) {
      startedFor = nil
      placed.forEach { $0.removeFromSuperview() }
      switch tier {
      case .fields:
        column.insertArrangedSubview(heading, at: 0)
        column.insertArrangedSubview(message, at: 1)
      case .message:
        column.insertArrangedSubview(heading, at: 0)
        body.insertArrangedSubview(message, at: 0)
      case .all, .buttons:
        body.insertArrangedSubview(heading, at: 0)
        body.insertArrangedSubview(message, at: 1)
      }
      // The line and the buttons: below the window, or, while the field
      // typed in cannot fit whole above them, in it after the fields.
      let bottom = tier == .buttons ? body : column
      for view in [divider, line, buttons] { bottom.addArrangedSubview(view) }
      column.setCustomSpacing(8, after: scroll)
      message.isHidden = (message.text ?? "").isEmpty
      if tier == .buttons {
        // The buttons are below, out of sight: the window says it scrolls.
        DispatchQueue.main.async { [weak self] in self?.scroll.flashScrollIndicators() }
      }
      setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
      buttons.refresh()
      startedFor = nil
      setNeedsLayout()
    }
  }

  /// A date or date-time field: the compact system picker with Clear while
  /// it holds a date, Add while it holds none, and a server's default the
  /// picker can't show written out as it came, with Clear, until the person
  /// clears it and adds their own. What it writes is `ElicitationDates`'.
  final class ElicitationDateField: UIView {
    /// The field's text now: what the picker wrote, or nil once cleared.
    var onChange: ((String?) -> Void)?
    var text: String? {
      didSet { redraw() }
    }
    var isEnabled = true {
      didSet {
        for control in [picker, clear, add] as [UIControl] { control.isEnabled = isEnabled }
      }
    }

    private let field: ChatElicitationFieldDto
    private let picker = UIDatePicker()
    private let written = UILabel()
    private let clear = UIButton(configuration: .plain())
    private let add = UIButton(configuration: .plain())

    init(field: ChatElicitationFieldDto, strings: ConduitStrings) {
      self.field = field
      super.init(frame: .zero)
      picker.preferredDatePickerStyle = .compact
      picker.datePickerMode = field.format == .date ? .date : .dateAndTime
      // Four-digit years, as the wire takes them.
      let calendar = ElicitationDates.calendar(.current)
      picker.minimumDate = calendar.date(from: DateComponents(year: 1, month: 1, day: 1))
      picker.maximumDate = calendar.date(from: DateComponents(year: 9999, month: 12, day: 31, hour: 23, minute: 59))
      picker.addAction(UIAction { [weak self] _ in self?.picked() }, for: .valueChanged)
      written.font = .preferredFont(forTextStyle: .body)
      written.adjustsFontForContentSizeCategory = true
      written.numberOfLines = 0
      clear.configuration?.title = strings.clear
      clear.configuration?.baseForegroundColor = .secondaryLabel
      clear.addAction(UIAction { [weak self] _ in self?.cleared() }, for: .primaryActionTriggered)
      add.configuration?.title = strings.settingsAddAction
      add.addAction(UIAction { [weak self] _ in self?.added() }, for: .primaryActionTriggered)
      for button in [clear, add] {
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.setContentHuggingPriority(.required, for: .horizontal)
      }
      let row = UIStackView(arrangedSubviews: [picker, written, add, UIView(), clear])
      row.axis = .horizontal
      row.alignment = .center
      row.spacing = 8
      row.translatesAutoresizingMaskIntoConstraints = false
      addSubview(row)
      NSLayoutConstraint.activate([
        row.leadingAnchor.constraint(equalTo: leadingAnchor),
        row.trailingAnchor.constraint(equalTo: trailingAnchor),
        row.topAnchor.constraint(equalTo: topAnchor),
        row.bottomAnchor.constraint(equalTo: bottomAnchor),
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      ])
      redraw()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func redraw() {
      let shown = text.flatMap { ElicitationDates.parse($0, field.format, in: .current) }
      if let shown { picker.date = shown }
      picker.isHidden = shown == nil
      written.text = shown == nil ? text : nil
      written.isHidden = shown != nil || text == nil
      clear.isHidden = text == nil
      add.isHidden = text != nil
    }

    private func picked() {
      let now = ElicitationDates.wire(picker.date, field.format, in: .current)
      text = now
      onChange?(now)
    }

    private func added() {
      picker.date = Date()
      picked()
    }

    private func cleared() {
      text = nil
      onChange?(nil)
      UIAccessibility.post(notification: .layoutChanged, argument: add)
    }
  }
#endif
