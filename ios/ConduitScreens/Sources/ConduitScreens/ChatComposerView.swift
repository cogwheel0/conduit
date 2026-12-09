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
    private var fieldHeight: NSLayoutConstraint!
    private var button: ComposerRules.Button = .send(enabled: false)
    private var strings: ConduitStrings?

    /// T3 Code's numbers.
    static let radius: CGFloat = 27
    static let buttonSide: CGFloat = 30
    static let target: CGFloat = 44
    static let maxLines: CGFloat = 5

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
        control.setPreferredSymbolConfiguration(
          UIImage.SymbolConfiguration(textStyle: .body, scale: .medium), forImageIn: .normal)
      }
      primary.layer.cornerRadius = Self.buttonSide / 2
      primary.clipsToBounds = true
      primary.addAction(UIAction { [weak self] _ in self?.onPrimary?() }, for: .primaryActionTriggered)

      for view in [pill, field, placeholder, plus, microphone, primary] as [UIView] {
        view.translatesAutoresizingMaskIntoConstraints = false
      }
      addSubview(pill)
      for view in [plus, field, placeholder, microphone, primary] as [UIView] {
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
        plus.widthAnchor.constraint(equalToConstant: Self.target),
        plus.heightAnchor.constraint(equalToConstant: Self.target),

        field.leadingAnchor.constraint(equalTo: plus.trailingAnchor, constant: 2),
        field.topAnchor.constraint(equalTo: content.topAnchor, constant: 7),
        field.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7),
        fieldHeight,

        placeholder.leadingAnchor.constraint(equalTo: field.leadingAnchor),
        placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor),
        placeholder.centerYAnchor.constraint(equalTo: field.topAnchor, constant: 20),

        microphone.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 2),
        microphone.bottomAnchor.constraint(equalTo: plus.bottomAnchor),
        microphone.widthAnchor.constraint(equalToConstant: Self.target),
        microphone.heightAnchor.constraint(equalToConstant: Self.target),

        primary.leadingAnchor.constraint(equalTo: microphone.trailingAnchor, constant: 0),
        primary.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
        primary.centerYAnchor.constraint(equalTo: plus.centerYAnchor),
        primary.widthAnchor.constraint(equalToConstant: Self.buttonSide),
        primary.heightAnchor.constraint(equalToConstant: Self.buttonSide),
      ])
      showButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// What the field holds. Setting it is not an edit.
    var text: String {
      get { field.text ?? "" }
      set {
        guard newValue != field.text else { return }
        field.text = newValue
        fit()
      }
    }

    var isEditing: Bool { field.isFirstResponder }

    /// Return on a hardware keyboard sends (the app's setting).
    var sendOnEnter: Bool {
      get { field.sendOnEnter }
      set { field.sendOnEnter = newValue }
    }

    func endEditing() { field.resignFirstResponder() }

    func show(button: ComposerRules.Button, strings: ConduitStrings) {
      self.strings = strings
      placeholder.text = strings.messageHintText
      plus.accessibilityLabel = strings.attachments
      microphone.accessibilityLabel = strings.dictation
      field.accessibilityLabel = strings.messageHintText
      guard button != self.button || primary.accessibilityLabel == nil else { return }
      self.button = button
      showButton()
    }

    private func showButton() {
      let symbol: String
      let fill: UIColor
      switch button {
      case .stop:
        symbol = "stop.fill"
        fill = .systemRed
        primary.isEnabled = true
        primary.accessibilityLabel = strings?.stopGenerating
      case .send(let enabled):
        symbol = "arrow.up"
        fill = enabled ? .label : .tertiaryLabel
        primary.isEnabled = enabled
        primary.accessibilityLabel = strings?.send
      }
      primary.setImage(
        UIImage(
          systemName: symbol,
          withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)),
        for: .normal)
      primary.backgroundColor = fill
      primary.tintColor = .systemBackground
    }

    /// The field's height: its text, up to `maxLines`, then it scrolls.
    private func fit() {
      placeholder.isHidden = !(field.text ?? "").isEmpty
      let width = field.bounds.width
      guard width > 0 else { return }
      let lineHeight = field.font?.lineHeight ?? 20
      let insets = field.textContainerInset.top + field.textContainerInset.bottom
      let most = ceil(lineHeight * Self.maxLines + insets)
      let fits = ceil(field.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
      let height = min(max(fits, ceil(lineHeight + insets)), most)
      field.isScrollEnabled = fits > most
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
      guard ComposerRules.sends(key, sendOnEnter: sendOnEnter) else { return false }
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
      var commands = [
        UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturn))
      ]
      if sendOnEnter {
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
