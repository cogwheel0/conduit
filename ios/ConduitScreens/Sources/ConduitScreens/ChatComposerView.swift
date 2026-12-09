#if os(iOS)
  import ConduitStrings
  import UIKit

  /// The native chat page's composer, as T3 Code's: one floating glass pill
  /// with plus, the text, a microphone and a round Send that becomes Stop.
  /// The text grows to a few lines, then scrolls. Plus and the microphone
  /// hand over to the standard chat page in this version.
  final class ChatComposerView: UIView, UITextViewDelegate {
    /// The person changed the text.
    var onEdit: ((String) -> Void)?
    /// Send or Stop, by the button or a key that sends.
    var onPrimary: (() -> Void)?
    var onAttach: (() -> Void)?
    var onDictate: (() -> Void)?

    private let pill: UIVisualEffectView
    private let field = ComposerTextView(usingTextLayoutManager: true)
    private let placeholder = UILabel()
    private let plus = UIButton(type: .system)
    private let microphone = UIButton(type: .system)
    private let primary = UIButton(type: .system)
    private let disc = UIView()
    private var fieldHeight: NSLayoutConstraint!
    private var targets: [NSLayoutConstraint] = []
    private var button: ComposerRules.Button = .send(enabled: false)
    private var strings: ConduitStrings?
    /// The page's text and page colours: Send is a disc of the one with an
    /// arrow of the other, whatever the appearance.
    private var ink: UIColor = .label
    private var paper: UIColor = .systemBackground
    private var shown: (button: ComposerRules.Button, strings: String?, ink: UIColor, paper: UIColor)?

    /// T3 Code's numbers.
    static let radius: CGFloat = 27
    static let buttonSide: CGFloat = 30
    static let target: CGFloat = 44
    static let maxLines: CGFloat = 5
    /// What the pill holds beside the field, across: plus and its gaps, the
    /// microphone, Send and the end gap (the constraints below).
    static let besideField: CGFloat = 5 + target + 2 + 2 + target + buttonSide + 12
    /// The plus and microphone glyphs grow with the text up to this.
    static let largestGlyph: CGFloat = 28

    /// The field's width in a composer `width` wide, known before the field
    /// itself is laid out.
    static func fieldWidth(composer width: CGFloat) -> CGFloat {
      max(0, width - besideField)
    }

    override init(frame: CGRect) {
      if #available(iOS 26, *) {
        pill = UIVisualEffectView(effect: UIGlassEffect())
      } else {
        pill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
      }
      super.init(frame: frame)
      pill.layer.cornerRadius = Self.radius
      pill.layer.cornerCurve = .continuous
      pill.clipsToBounds = true
      layer.shadowColor = UIColor.black.cgColor
      layer.shadowRadius = 14
      layer.shadowOffset = CGSize(width: 0, height: 6)
      updateShadow()

      field.delegate = self
      field.backgroundColor = .clear
      field.font = .preferredFont(forTextStyle: .body)
      field.adjustsFontForContentSizeCategory = true
      field.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
      field.textContainer.lineFragmentPadding = 0
      field.isScrollEnabled = false
      field.scrollsToTop = false
      field.onKey = { [weak self] key in self?.key(key) ?? false }
      placeholder.font = .preferredFont(forTextStyle: .body)
      placeholder.adjustsFontForContentSizeCategory = true
      placeholder.textColor = .placeholderText
      placeholder.isAccessibilityElement = false

      plus.setImage(UIImage(systemName: "plus"), for: .normal)
      plus.addAction(UIAction { [weak self] _ in self?.onAttach?() }, for: .primaryActionTriggered)
      microphone.setImage(UIImage(systemName: "mic"), for: .normal)
      microphone.addAction(UIAction { [weak self] _ in self?.onDictate?() }, for: .primaryActionTriggered)
      for control in [plus, microphone] {
        control.tintColor = .secondaryLabel
      }
      // A 30-point disc in a 44-point target: the disc is drawn behind the
      // button's image and takes no touches of its own.
      disc.layer.cornerRadius = Self.buttonSide / 2
      disc.layer.cornerCurve = .circular
      disc.isUserInteractionEnabled = false
      primary.addAction(UIAction { [weak self] _ in self?.onPrimary?() }, for: .primaryActionTriggered)

      for view in [pill, field, placeholder, plus, microphone, primary, disc] as [UIView] {
        view.translatesAutoresizingMaskIntoConstraints = false
      }
      addSubview(pill)
      // Send's 44-point target reaches 7 points over the microphone's: the
      // microphone is on top there, so a touch on it never sends or stops.
      for view in [plus, field, placeholder, disc, primary, microphone] as [UIView] {
        pill.contentView.addSubview(view)
      }
      let content = pill.contentView
      fieldHeight = field.heightAnchor.constraint(equalToConstant: 40)
      NSLayoutConstraint.activate([
        pill.topAnchor.constraint(equalTo: topAnchor),
        pill.bottomAnchor.constraint(equalTo: bottomAnchor),
        pill.leadingAnchor.constraint(equalTo: leadingAnchor),
        pill.trailingAnchor.constraint(equalTo: trailingAnchor),
        pill.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.radius * 2),

        plus.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 5),
        plus.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),

        field.leadingAnchor.constraint(equalTo: plus.trailingAnchor, constant: 2),
        field.topAnchor.constraint(equalTo: content.topAnchor, constant: 7),
        field.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7),
        fieldHeight,

        placeholder.leadingAnchor.constraint(equalTo: field.leadingAnchor),
        placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor),
        placeholder.centerYAnchor.constraint(equalTo: field.topAnchor, constant: 20),

        microphone.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 2),
        microphone.bottomAnchor.constraint(equalTo: plus.bottomAnchor),

        disc.leadingAnchor.constraint(equalTo: microphone.trailingAnchor),
        disc.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
        disc.centerYAnchor.constraint(equalTo: plus.centerYAnchor),
        disc.widthAnchor.constraint(equalToConstant: Self.buttonSide),
        disc.heightAnchor.constraint(equalToConstant: Self.buttonSide),
        primary.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
        primary.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
        primary.widthAnchor.constraint(equalToConstant: Self.target),
        primary.heightAnchor.constraint(equalToConstant: Self.target),
      ])
      targets = [plus, microphone].flatMap { control in
        [
          control.widthAnchor.constraint(equalToConstant: Self.target),
          control.heightAnchor.constraint(equalToConstant: Self.target),
        ]
      }
      NSLayoutConstraint.activate(targets)
      sizeGlyphs()
      showButton()
    }

    /// Plus and the microphone follow the text size, as the answer bar's
    /// icons do, up to `largestGlyph`; their targets grow with them.
    private func sizeGlyphs() {
      let size = min(
        UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traitCollection),
        Self.largestGlyph)
      let symbol = UIImage.SymbolConfiguration(pointSize: size, weight: .regular)
      plus.setPreferredSymbolConfiguration(symbol, forImageIn: .normal)
      microphone.setPreferredSymbolConfiguration(symbol, forImageIn: .normal)
      let side = max(Self.target, ceil(size * 1.6))
      for constraint in targets where constraint.constant != side { constraint.constant = side }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// What the field holds. Setting it is not an edit.
    var text: String {
      get { field.text ?? "" }
      set {
        guard newValue != field.text else { return }
        field.text = newValue
        // Before the composer is laid out it has no width to fit to: it
        // fits again once it has.
        fit()
        setNeedsLayout()
      }
    }

    var isEditing: Bool { field.isFirstResponder }

    /// Whether the field takes typing (`SharedDraft.composerHolds`): not
    /// while the chat's saved draft is still being read.
    var takesTyping: Bool {
      get { field.isEditable }
      set {
        guard newValue != field.isEditable else { return }
        if !newValue { field.resignFirstResponder() }
        field.isEditable = newValue
      }
    }

    /// Return on a hardware keyboard sends (the app's setting).
    var sendOnEnter: Bool {
      get { field.sendOnEnter }
      set { field.sendOnEnter = newValue }
    }

    func endEditing() { field.resignFirstResponder() }

    /// Puts the caret in the field, its end.
    func focus() {
      field.becomeFirstResponder()
      field.selectedRange = NSRange(location: (field.text ?? "").utf16.count, length: 0)
    }

    /// The field, for VoiceOver to land on.
    var textField: UIView { field }

    func show(button: ComposerRules.Button, strings: ConduitStrings, ink: UIColor, paper: UIColor) {
      // Labels, words and colours are set only when one of them changed: a
      // button with an image always has a label (UIKit's, from the symbol).
      if let shown, shown.button == button, shown.strings == strings.localization,
        shown.ink == ink, shown.paper == paper
      {
        return
      }
      shown = (button, strings.localization, ink, paper)
      self.strings = strings
      self.button = button
      self.ink = ink
      self.paper = paper
      placeholder.text = strings.messageHintText
      plus.accessibilityLabel = strings.attachments
      microphone.accessibilityLabel = strings.dictation
      field.accessibilityLabel = strings.messageHintText
      showButton()
    }

    private func showButton() {
      let symbol: String
      let fill: UIColor
      let glyph: UIColor
      switch button {
      case .stop:
        symbol = "stop.fill"
        fill = .systemRed
        glyph = .white
        primary.isEnabled = true
        primary.accessibilityLabel = strings?.stopGenerating
      case .send(let enabled):
        symbol = "arrow.up"
        fill = enabled ? ink : ink.withAlphaComponent(0.25)
        glyph = paper
        primary.isEnabled = enabled
        primary.accessibilityLabel = strings?.send
      }
      // Drawn in its own colour, so neither the disabled tint nor the
      // appearance changes it.
      let image = UIImage(
        systemName: symbol,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))?
        .withTintColor(glyph, renderingMode: .alwaysOriginal)
      primary.setImage(image, for: .normal)
      primary.setImage(image, for: .disabled)
      disc.backgroundColor = fill
    }

    /// The field's height: its text, up to `maxLines`, then it scrolls. Its
    /// width comes from the composer's, which is known first.
    private func fit() {
      placeholder.isHidden = !(field.text ?? "").isEmpty
      let width = Self.fieldWidth(composer: bounds.width)
      guard width > 0 else { return }
      let fits = ceil(field.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
      let fitted = ComposerLayout.fieldHeight(
        fits: Double(fits), lineHeight: Double(field.font?.lineHeight ?? 20),
        insets: Double(field.textContainerInset.top + field.textContainerInset.bottom),
        maxLines: Double(Self.maxLines))
      let height = CGFloat(fitted.height)
      field.isScrollEnabled = fitted.scrolls
      if fieldHeight.constant != height {
        fieldHeight.constant = height
        // The page's stack and the list's inset follow it.
        superview?.setNeedsLayout()
      }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      fit()
      layer.shadowPath =
        UIBezierPath(roundedRect: bounds, cornerRadius: Self.radius).cgPath
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      updateShadow()
      sizeGlyphs()
      setNeedsLayout()
    }

    private func updateShadow() {
      layer.shadowOpacity = traitCollection.userInterfaceStyle == .dark ? 0.35 : 0.15
    }

    func textViewDidChange(_ textView: UITextView) {
      fit()
      onEdit?(textView.text ?? "")
    }

    private func key(_ key: ComposerRules.Key) -> Bool {
      guard ComposerRules.sends(key, sendOnEnter: sendOnEnter, composing: field.markedTextRange != nil)
      else { return false }
      onPrimary?()
      return true
    }
  }

  /// The composer's field, with Return per the app's setting and ⌘↩ on a
  /// hardware keyboard. The on-screen Return is always a new line.
  final class ComposerTextView: UITextView {
    var sendOnEnter = false
    /// A Return that sends: true when it did.
    var onKey: ((ComposerRules.Key) -> Bool)?

    override var keyCommands: [UIKeyCommand]? {
      // While an input method composes, Return confirms its text: no
      // command takes it from the system.
      let composing = markedTextRange != nil
      if composing { return [] }
      var commands = [
        UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturn))
      ]
      if ComposerRules.takesReturn(sendOnEnter: sendOnEnter, composing: composing) {
        commands.append(UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(plainReturn)))
        commands.append(UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(shiftReturn)))
      }
      for command in commands { command.wantsPriorityOverSystemBehavior = true }
      return commands
    }

    @objc private func commandReturn() { _ = onKey?(.command) }

    @objc private func plainReturn() {
      if onKey?(.plain) != true { insertText("\n") }
    }

    @objc private func shiftReturn() { insertText("\n") }
  }
#endif
