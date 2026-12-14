#if os(iOS)
  import ConduitStrings
  import UIKit

  /// The native chat page's composer, as T3 Code's: one floating glass pill
  /// with plus, the text, a microphone and a round Send that becomes Stop.
  /// While an answer runs it does what the core's busy rule says
  /// (`ComposerFace`): the round button queues or sends next, Stop stands
  /// in the microphone's place, and Steer in plus's.
  /// The text grows to a few lines, then scrolls. While the app dictates,
  /// Cancel stands where plus was, Done where the microphone was, and a
  /// level meter where Send was (`DictationFace`).
  final class ChatComposerView: UIView, UITextViewDelegate {
    /// The person changed the text.
    var onEdit: ((String) -> Void)?
    /// The round button.
    var onPrimary: (() -> Void)?
    /// A Return that sends (a hardware keyboard's).
    var onReturnKey: (() -> Void)?
    /// Stop in the microphone's place.
    var onStop: (() -> Void)?
    var onSteer: (() -> Void)?
    /// Redirect, in Steer's menu.
    var onRedirect: (() -> Void)?
    var onAttach: (() -> Void)?
    var onDictate: (() -> Void)?
    var onCancelDictation: (() -> Void)?
    var onStopDictation: (() -> Void)?
    /// A chip's Remove, by the tray item's key.
    var onRemoveAttachment: ((String) -> Void)?
    /// A switch's mark tapped: it goes off, by the panel action's id.
    var onSwitchOff: ((String) -> Void)?
    /// A failed chip tapped: its words.
    var onShowAttachmentError: ((String) -> Void)?
    /// A paste holding images, while `pastesImages`: true when it was
    /// taken; false leaves the paste to the field.
    var onPasteImages: (([NSItemProvider]) -> Bool)? {
      get { field.onPasteImages }
      set { field.onPasteImages = newValue }
    }

    private let pill: UIVisualEffectView
    private let field = ComposerTextView(usingTextLayoutManager: true)
    private let placeholder = UILabel()
    private let plus = UIButton(type: .system)
    /// Steer, a plain text button in plus's place. A tap steers; where the
    /// gateway offers Redirect, a tap opens its menu of Steer and Redirect
    /// instead, and a chevron says it has one.
    private let steer = UIButton(configuration: .plain())
    private let microphone = UIButton(type: .system)
    private let primary = UIButton(type: .system)
    private let disc = UIView()
    private let meter = LevelMeter()
    private let strip = ComposerTrayStrip()
    private var stripTop: NSLayoutConstraint!
    private var fieldAfterPlus: NSLayoutConstraint!
    private var fieldAtEdge: NSLayoutConstraint!
    private var fieldAfterSteer: NSLayoutConstraint!
    private let working = UIActivityIndicatorView(style: .medium)
    private var face = DictationFace(.idle)
    private var fieldHeight: NSLayoutConstraint!
    /// The controls' centre on the field's last line, above its bottom inset.
    private var lastLine: NSLayoutConstraint!
    private var targets: [NSLayoutConstraint] = []
    private var busy = ComposerFace(disc: .send(enabled: false))
    private var strings: ConduitStrings?
    /// The page's text and page colours: Send is a disc of the one with an
    /// arrow of the other, whatever the appearance.
    private var ink: UIColor = .label
    private var paper: UIColor = .systemBackground
    private var shown: (face: ComposerFace, strings: String?, ink: UIColor, paper: UIColor)?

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
      // It wraps as typed text would, and the field grows for it.
      placeholder.numberOfLines = 0
      placeholder.isAccessibilityElement = false

      plus.setImage(UIImage(systemName: "plus"), for: .normal)
      plus.addAction(UIAction { [weak self] _ in self?.leadingTapped() }, for: .primaryActionTriggered)
      steer.isHidden = true
      steer.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 6)
      steer.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .headline)
        return attributes
      }
      steer.setContentHuggingPriority(.required, for: .horizontal)
      steer.setContentCompressionResistancePriority(.required, for: .horizontal)
      steer.addAction(UIAction { [weak self] _ in self?.steerTapped() }, for: .primaryActionTriggered)
      microphone.setImage(UIImage(systemName: "mic"), for: .normal)
      microphone.addAction(UIAction { [weak self] _ in self?.trailingTapped() }, for: .primaryActionTriggered)
      meter.isHidden = true
      meter.isAccessibilityElement = false
      meter.isUserInteractionEnabled = false
      working.hidesWhenStopped = true
      working.isUserInteractionEnabled = false
      strip.onRemove = { [weak self] key in self?.onRemoveAttachment?(key) }
      strip.onSwitchOff = { [weak self] id in self?.onSwitchOff?(id) }
      strip.onShowError = { [weak self] words in self?.onShowAttachmentError?(words) }
      for control in [plus, microphone] {
        control.tintColor = .secondaryLabel
      }
      // A 30-point disc in a 44-point target: the disc is drawn behind the
      // button's image and takes no touches of its own.
      disc.layer.cornerRadius = Self.buttonSide / 2
      disc.layer.cornerCurve = .circular
      disc.isUserInteractionEnabled = false
      primary.addAction(UIAction { [weak self] _ in self?.onPrimary?() }, for: .primaryActionTriggered)

      for view in [pill, field, placeholder, plus, steer, microphone, primary, disc, meter, working, strip] as [UIView] {
        view.translatesAutoresizingMaskIntoConstraints = false
      }
      addSubview(pill)
      // Send's 44-point target reaches 7 points over the microphone's: the
      // microphone is on top there, so a touch on it never sends or stops.
      for view in [strip, plus, steer, field, placeholder, disc, meter, primary, microphone, working] as [UIView] {
        pill.contentView.addSubview(view)
      }
      let content = pill.contentView
      fieldHeight = field.heightAnchor.constraint(equalToConstant: 40)
      lastLine = plus.centerYAnchor.constraint(equalTo: field.bottomAnchor)
      // Short of the pill's edge it gives way: one default line keeps the
      // controls 5 points off the bottom, as before.
      lastLine.priority = .defaultHigh
      stripTop = strip.topAnchor.constraint(equalTo: content.topAnchor, constant: 0)
      fieldAfterPlus = field.leadingAnchor.constraint(equalTo: plus.trailingAnchor, constant: 2)
      fieldAtEdge = field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16)
      fieldAfterSteer = field.leadingAnchor.constraint(equalTo: steer.trailingAnchor, constant: 2)
      NSLayoutConstraint.activate([
        pill.topAnchor.constraint(equalTo: topAnchor),
        pill.bottomAnchor.constraint(equalTo: bottomAnchor),
        pill.leadingAnchor.constraint(equalTo: leadingAnchor),
        pill.trailingAnchor.constraint(equalTo: trailingAnchor),
        pill.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.radius * 2),

        plus.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 5),
        plus.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -5),
        lastLine,

        fieldAfterPlus,
        steer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 5),
        steer.centerYAnchor.constraint(equalTo: plus.centerYAnchor),
        steer.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.target),
        stripTop,
        strip.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
        strip.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
        field.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: 7),
        field.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7),
        fieldHeight,

        // Where the field draws its first line, at every text size.
        placeholder.leadingAnchor.constraint(equalTo: field.leadingAnchor),
        placeholder.trailingAnchor.constraint(equalTo: field.trailingAnchor),
        placeholder.topAnchor.constraint(equalTo: field.topAnchor, constant: field.textContainerInset.top),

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
        meter.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
        meter.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
        meter.widthAnchor.constraint(equalToConstant: Self.buttonSide),
        meter.heightAnchor.constraint(equalToConstant: LevelMeter.height),
        working.centerXAnchor.constraint(equalTo: microphone.centerXAnchor),
        working.centerYAnchor.constraint(equalTo: microphone.centerYAnchor),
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

    /// The field offers to paste an image (the app takes them here).
    var pastesImages: Bool {
      get { field.pastesImages }
      set { field.pastesImages = newValue }
    }

    func endEditing() { field.resignFirstResponder() }

    /// Puts the caret in the field, its end.
    func focus() {
      field.becomeFirstResponder()
      field.selectedRange = NSRange(location: (field.text ?? "").utf16.count, length: 0)
    }

    /// Where the field's caret or selection is, in UTF-16 units; kept
    /// while the field is not editing.
    var selection: NSRange { field.selectedRange }

    /// Puts the caret in the field at `offset`, in UTF-16 units.
    func focus(at offset: Int) {
      field.becomeFirstResponder()
      field.selectedRange = NSRange(location: min(max(offset, 0), (field.text ?? "").utf16.count), length: 0)
      field.scrollRangeToVisible(field.selectedRange)
    }

    /// The field, for VoiceOver to land on.
    var textField: UIView { field }

    /// Whether plus offers anything (the app's panel lists something).
    var attachOffered = true {
      didSet { if attachOffered != oldValue { showFace() } }
    }

    /// The app's panel is in the keyboard's place.
    var panelShown: Bool { field.inputView != nil }

    /// Puts `panel` in the keyboard's place, or the keyboard back with nil.
    func showPanel(_ panel: UIView?) {
      guard panel !== field.inputView else { return }
      field.inputView = panel
      if panel != nil, !field.isFirstResponder {
        field.becomeFirstResponder()
      } else {
        field.reloadInputViews()
      }
      showFace()
    }

    /// The tray's chips and the switches that are on, inside the pill.
    func show(tray: [ChatPageFacts.TrayItem], switches: [ChatPageFacts.ActiveSwitch], strings: ConduitStrings) {
      strip.show(tray: tray, switches: switches, strings: strings)
      // The chips' row keeps its own room above them, for Remove.
      let top: CGFloat = strip.isEmpty ? 0 : 2
      if stripTop.constant != top {
        stripTop.constant = top
        superview?.setNeedsLayout()
      }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
      // The keyboard went with the panel: the next tap in the field types.
      if field.inputView != nil {
        field.inputView = nil
        showFace()
      }
    }

    /// Whether the microphone is offered: not while a question is edited.
    var dictationOffered = true {
      didSet { if dictationOffered != oldValue { showFace() } }
    }

    /// The pill as the app's dictation stands.
    func show(dictation face: DictationFace) {
      guard face != self.face else { return }
      self.face = face
      showFace()
    }

    /// How loud the dictation hears the person, 0 to 10.
    func level(_ level: Int) {
      meter.level(level)
    }

    private func leadingTapped() {
      switch face.leading {
      case .plus: onAttach?()
      case .cancel(let enabled): if enabled { onCancelDictation?() }
      }
    }

    private func trailingTapped() {
      switch face.trailing {
      case .microphone: if busy.stopAside { onStop?() } else { onDictate?() }
      case .done(let enabled): if enabled { onStopDictation?() }
      case .working: break
      }
    }

    /// A tap steers only while Steer has no menu.
    private func steerTapped() {
      if ComposerRules.steerButton(busy) == .steers { onSteer?() }
    }

    /// Steer's menu, where the gateway offers Redirect: Steer, after its
    /// next step, and Redirect, which changes its course now. A tap (and a
    /// VoiceOver activation) opens it, and VoiceOver reads both items there.
    private func steerMenu(_ redirect: Bool) {
      // The chevron changes Steer's width, and so the field's.
      let toggles = redirect != (steer.menu != nil)
      defer {
        if toggles {
          fit()
          setNeedsLayout()
        }
      }
      guard redirect, let strings else {
        steer.menu = nil
        steer.showsMenuAsPrimaryAction = false
        steer.configuration?.image = nil
        steer.accessibilityHint = nil
        return
      }
      steer.menu = UIMenu(children: [
        UIAction(title: strings.hermesTurnSteer, subtitle: strings.hermesTurnSteerDetail) { [weak self] _ in
          self?.onSteer?()
        },
        UIAction(title: strings.hermesTurnRedirect, subtitle: strings.hermesTurnRedirectDetail) { [weak self] _ in
          self?.onRedirect?()
        },
      ])
      steer.showsMenuAsPrimaryAction = true
      steer.configuration?.image = UIImage(
        systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2))
      steer.configuration?.imagePlacement = .trailing
      steer.configuration?.imagePadding = 3
      steer.accessibilityHint = strings.hermesTurnSteerMenuHint
    }

    private func showFace() {
      let plusShown: Bool
      switch face.leading {
      case .plus:
        // While the panel is up, plus brings the keyboard back.
        plus.setImage(UIImage(systemName: panelShown ? "keyboard" : "plus"), for: .normal)
        plus.isEnabled = true
        plus.accessibilityLabel = strings?.attachments
        plus.accessibilityTraits = panelShown ? [.button, .selected] : .button
        plusShown = attachOffered && !busy.steer
      case .cancel(let enabled):
        plus.setImage(UIImage(systemName: "xmark"), for: .normal)
        plus.isEnabled = enabled
        plus.accessibilityLabel = strings?.cancel
        plus.accessibilityTraits = .button
        plusShown = true
      }
      // Hermes takes words alone, so Steer has plus's place.
      let steerShown = busy.steer && face.leading == .plus
      steer.configuration?.title = strings?.hermesTurnSteer
      steer.accessibilityLabel = strings?.hermesTurnSteer
      steer.isEnabled = busy.steerEnabled
      steerMenu(busy.redirect)
      if plus.isHidden == plusShown || steer.isHidden == steerShown {
        plus.isHidden = !plusShown
        steer.isHidden = !steerShown
        fieldAfterPlus.isActive = false
        fieldAtEdge.isActive = false
        fieldAfterSteer.isActive = false
        (steerShown ? fieldAfterSteer : plusShown ? fieldAfterPlus : fieldAtEdge).isActive = true
        fit()
        setNeedsLayout()
      }
      switch face.trailing {
      case .microphone where busy.stopAside:
        // The round button does something else now: Stop moves here.
        microphone.setImage(UIImage(systemName: "stop.fill"), for: .normal)
        microphone.isHidden = false
        microphone.isEnabled = true
        microphone.accessibilityLabel = strings?.stopGenerating
        working.stopAnimating()
      case .microphone:
        microphone.setImage(UIImage(systemName: "mic"), for: .normal)
        microphone.isHidden = !dictationOffered
        microphone.isEnabled = true
        microphone.accessibilityLabel = strings?.dictation
        working.stopAnimating()
      case .done(let enabled):
        microphone.setImage(UIImage(systemName: "checkmark"), for: .normal)
        microphone.isHidden = false
        microphone.isEnabled = enabled
        microphone.accessibilityLabel = strings?.stopRecording
        working.stopAnimating()
      case .working:
        microphone.isHidden = true
        working.startAnimating()
      }
      let meterShown = face.primary == .meter
      meter.isHidden = !meterShown
      primary.isHidden = meterShown
      disc.isHidden = meterShown
      if !meterShown { meter.level(0) }
    }

    func show(face busy: ComposerFace, strings: ConduitStrings, ink: UIColor, paper: UIColor) {
      // Labels, words and colours are set only when one of them changed: a
      // button with an image always has a label (UIKit's, from the symbol).
      if let shown, shown.face == busy, shown.strings == strings.localization,
        shown.ink == ink, shown.paper == paper
      {
        return
      }
      shown = (busy, strings.localization, ink, paper)
      self.strings = strings
      self.busy = busy
      self.ink = ink
      self.paper = paper
      placeholder.text = strings.messageHintText
      field.accessibilityLabel = strings.messageHintText
      meter.color = ink
      showFace()
      showButton()
    }

    private func showButton() {
      let symbol: String
      let fill: UIColor
      let glyph: UIColor
      switch busy.disc {
      case .stop:
        symbol = "stop.fill"
        fill = .systemRed
        glyph = .white
        primary.isEnabled = true
        primary.accessibilityLabel = strings?.stopGenerating
      case .voiceCall:
        symbol = "waveform"
        fill = ink
        glyph = paper
        primary.isEnabled = true
        primary.accessibilityLabel = strings?.voiceCallTitle
      case .send(let enabled), .queue(let enabled), .sendNext(let enabled):
        symbol = "arrow.up"
        fill = enabled ? ink : ink.withAlphaComponent(0.25)
        glyph = paper
        primary.isEnabled = enabled
        primary.accessibilityLabel =
          switch busy.disc {
          case .queue: strings?.queueDraftAction
          case .sendNext: strings?.hermesTurnSendNext
          default: strings?.send
          }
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

    /// The field's height: its text, or the placeholder while it is empty,
    /// up to `maxLines`, then it scrolls. Its width comes from the
    /// composer's, which is known first.
    private func fit() {
      let empty = (field.text ?? "").isEmpty
      placeholder.isHidden = !empty
      // Without plus the field starts nearer the pill's edge; Steer takes
      // more than plus.
      let steerWidth = steer.isHidden ? 0 : steer.intrinsicContentSize.width - Self.target
      let width = Self.fieldWidth(composer: bounds.width) + (plus.isHidden && steer.isHidden ? 35 : 0) - steerWidth
      guard width > 0 else { return }
      let open = CGSize(width: width, height: .greatestFiniteMagnitude)
      let insets = field.textContainerInset.top + field.textContainerInset.bottom
      var fits = ceil(field.sizeThatFits(open).height)
      if empty { fits = max(fits, ceil(placeholder.sizeThatFits(open).height) + insets) }
      let lineHeight = field.font?.lineHeight ?? 20
      let fitted = ComposerLayout.fieldHeight(
        fits: Double(fits), lineHeight: Double(lineHeight), insets: Double(insets), maxLines: Double(Self.maxLines))
      let centre = -(field.textContainerInset.bottom + lineHeight / 2)
      if lastLine.constant != centre { lastLine.constant = centre }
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
      (onReturnKey ?? onPrimary)?()
      return true
    }
  }

  /// The dictation's level: eight bars where Send stands, as T3 Code's
  /// compact meter. Under Reduce Motion it holds still.
  final class LevelMeter: UIView {
    static let height: CGFloat = 14
    private static let bars = 8
    private static let barWidth: CGFloat = 2
    /// Each bar's share of the level, so the bars do not move as one.
    private static let shape: [CGFloat] = [0.55, 0.8, 1, 0.7, 0.9, 0.6, 1, 0.75]
    private var layers: [CALayer] = []
    private var current = 0

    var color: UIColor = .label {
      didSet { for bar in layers { bar.backgroundColor = color.cgColor } }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      for _ in 0..<Self.bars {
        let bar = CALayer()
        bar.cornerRadius = Self.barWidth / 2
        bar.backgroundColor = color.cgColor
        layer.addSublayer(bar)
        layers.append(bar)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func level(_ level: Int) {
      let shown = UIAccessibility.isReduceMotionEnabled ? 5 : min(max(level, 0), 10)
      guard shown != current else { return }
      current = shown
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let gap = (bounds.width - CGFloat(Self.bars) * Self.barWidth) / CGFloat(Self.bars - 1)
      CATransaction.begin()
      CATransaction.setAnimationDuration(UIAccessibility.isReduceMotionEnabled ? 0 : 0.08)
      for (index, bar) in layers.enumerated() {
        let height = max(2, bounds.height * Self.shape[index] * CGFloat(current) / 10)
        bar.frame = CGRect(
          x: CGFloat(index) * (Self.barWidth + gap), y: (bounds.height - height) / 2,
          width: Self.barWidth, height: height)
      }
      CATransaction.commit()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      for bar in layers { bar.backgroundColor = color.resolvedColor(with: traitCollection).cgColor }
    }
  }

  /// The composer's field, with Return per the app's setting and ⌘↩ on a
  /// hardware keyboard. The on-screen Return is always a new line.
  final class ComposerTextView: UITextView {
    var sendOnEnter = false
    /// A Return that sends: true when it did.
    var onKey: ((ComposerRules.Key) -> Bool)?
    var pastesImages = false
    var onPasteImages: (([NSItemProvider]) -> Bool)?

    // `hasImages` only looks at the types on the pasteboard, which shows no
    // paste banner; the images are read once the person pastes.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
      if action == #selector(paste(_:)), pastesImages, isEditable, UIPasteboard.general.hasImages { return true }
      return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
      let board = UIPasteboard.general
      if pastesImages, isEditable, board.hasImages, onPasteImages?(board.itemProviders) == true { return }
      super.paste(sender)
    }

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
