import ConduitProtocol
import Foundation

/// An Open WebUI question card's answers, as the person gives them: the
/// core's `OpenWebUiPromptAnswers`, copied because the buttons follow every
/// tap and keystroke, and held to it by the core's own cases
/// (`packages/conduit_core/test/fixtures/transcript/prompt_answers.json`).
struct PromptAnswers: Equatable {
  enum Answer: Equatable {
    /// An option, by its place in the question's options.
    case option(Int)
    /// The person's own words, as typed.
    case other(String)
  }

  let questions: [ChatPromptQuestionDto]
  private(set) var answers: [String: Answer] = [:]
  /// The question on screen.
  private(set) var questionIndex = 0

  init(_ questions: [ChatPromptQuestionDto]) {
    self.questions = questions
  }

  var question: ChatPromptQuestionDto? { questions.indices.contains(questionIndex) ? questions[questionIndex] : nil }

  /// "2/3" while there is more than one question.
  var progress: String? { questions.count > 1 ? "\(questionIndex + 1)/\(questions.count)" : nil }

  var canGoPrevious: Bool { questionIndex > 0 }

  var hasNext: Bool { questionIndex < questions.count - 1 }

  /// Next may be pressed once the question on screen has an answer, even
  /// own words not typed yet.
  var canGoNext: Bool { hasNext && question.map { answers[$0.id] != nil } == true }

  /// Every question has an option, or own words that are not only spaces.
  var complete: Bool {
    !questions.isEmpty
      && questions.allSatisfy { question in
        switch answers[question.id] {
        case .option: true
        case .other(let text): !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case nil: false
        }
      }
  }

  mutating func previous() {
    if canGoPrevious { questionIndex -= 1 }
  }

  mutating func next() {
    if hasNext { questionIndex += 1 }
  }

  mutating func selectOption(_ questionId: String, _ index: Int) {
    answers[questionId] = .option(index)
  }

  /// The own-words field is chosen (the cursor put in it), with what it holds.
  mutating func selectOther(_ questionId: String, _ text: String) {
    answers[questionId] = .other(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  mutating func updateOther(_ questionId: String, _ text: String) {
    answers[questionId] = .other(text)
  }

  func isSelected(_ questionId: String, option index: Int) -> Bool { answers[questionId] == .option(index) }

  /// What Submit sends, in the questions' order: an option's place, or the
  /// words trimmed.
  var submission: [ChatPromptAnswerItem] {
    questions.compactMap { question in
      switch answers[question.id] {
      case .option(let index): ChatPromptAnswerItem(questionId: question.id, optionIndex: index)
      case .other(let text):
        ChatPromptAnswerItem(questionId: question.id, text: text.trimmingCharacters(in: .whitespacesAndNewlines))
      case nil: nil
      }
    }
  }
}

/// How a prompt card's buttons fill their width: in order, as many to a
/// row as fit, a new row when the next does not. One row at the usual text
/// sizes; at the largest, two short rows rather than one button a row, so
/// the options above keep room. A title is one line, unless it is wider
/// than a whole row even at the smallest shrink: then it wraps, never cut.
enum PromptButtonRows {
  /// How far a title wider than a whole row may shrink.
  static let minimumScale = 0.6

  struct Layout: Equatable {
    /// The rows, as indexes into the titles.
    var rows: [[Int]]
    /// Each title's font scale: 1, or less for one wider than a whole row.
    var scales: [Double]
  }

  /// The rows for titles whose one-line widths at the current font are
  /// `textWidths`, each button `insets` wider than its title, in a row
  /// `width` wide.
  static func layout(textWidths: [Double], width: Double, insets: Double, spacing: Double) -> Layout {
    let natural = textWidths.map { $0.rounded(.up) + insets }
    let scales = textWidths.indices.map { index in
      natural[index] > width && textWidths[index] > 0
        ? max(minimumScale, (width - insets) / textWidths[index]) : 1
    }
    return Layout(rows: pack(natural, width: width, spacing: spacing), scales: scales)
  }

  /// The rows, as indexes into `widths`. A button wider than the row has a
  /// row of its own.
  static func pack(_ widths: [Double], width: Double, spacing: Double) -> [[Int]] {
    var rows: [[Int]] = []
    var used = 0.0
    for (index, needed) in widths.enumerated() {
      if let last = rows.indices.last, used + spacing + needed <= width {
        rows[last].append(index)
        used += spacing + needed
      } else {
        rows.append([index])
        used = needed
      }
    }
    return rows
  }
}

#if os(iOS)
  import ConduitStrings
  import UIKit

  /// A prompt card's buttons, at the trailing edge, on as few rows as the
  /// width takes (`PromptButtonRows`), each title on one line at the text
  /// size's own font: only a title wider than a whole row shrinks, and one
  /// still wider at the smallest shrink wraps.
  final class PromptButtons: UIView {
    /// Each button's own room around its title: the measure adds it.
    static let insets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
    private let rows = UIStackView()
    private let buttons: [UIButton]
    private var packed: [[Int]] = []
    private var measured: (width: CGFloat, titles: [String], size: UIContentSizeCategory)?
    private var scales: [ObjectIdentifier: Double] = [:]
    /// Each button at least its title's one-line width (or the row's, when
    /// wider), so a row never squeezes a title that fits it.
    private var floors: [ObjectIdentifier: NSLayoutConstraint] = [:]

    init(_ buttons: [UIButton]) {
      self.buttons = buttons
      super.init(frame: .zero)
      for button in buttons {
        button.configuration?.contentInsets = Self.insets
        button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
          [weak self, weak button] in
          var attributes = $0
          let scale = button.flatMap { self?.scales[ObjectIdentifier($0)] } ?? 1
          attributes.font = Self.titleFont(scale: scale)
          return attributes
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
        button.setContentCompressionResistancePriority(UILayoutPriority(800), for: .vertical)
      }
      rows.axis = .vertical
      rows.alignment = .trailing
      rows.spacing = 0
      rows.translatesAutoresizingMaskIntoConstraints = false
      addSubview(rows)
      NSLayoutConstraint.activate([
        rows.leadingAnchor.constraint(equalTo: leadingAnchor),
        rows.trailingAnchor.constraint(equalTo: trailingAnchor),
        rows.topAnchor.constraint(equalTo: topAnchor),
        rows.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The titles' font: the body text style at the current size, scaled
    /// down only for a title wider than a whole row.
    static func titleFont(scale: Double) -> UIFont {
      let body = UIFont.preferredFont(forTextStyle: .body)
      return scale < 1 ? body.withSize(body.pointSize * scale) : body
    }

    /// A button was shown, hidden or retitled: the rows are worked out again.
    func refresh() {
      measured = nil
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard bounds.width > 0 else { return }
      let shown = buttons.indices.filter { !buttons[$0].isHidden }
      let titles = shown.map { buttons[$0].configuration?.title ?? "" }
      let size = traitCollection.preferredContentSizeCategory
      // Measured from the titles themselves, one line at the current font,
      // never from the buttons as they are laid out (a squeezed button
      // reports its wrapped width).
      guard measured.map({ $0.width != bounds.width || $0.titles != titles || $0.size != size }) ?? true
      else { return }
      measured = (bounds.width, titles, size)
      let font = Self.titleFont(scale: 1)
      // The room a button takes around its title as this system lays it out,
      // its own padding included, which can be more than the insets it was
      // given: a title measured to fit with less would be cut, not shrunk.
      var insets = Double(Self.insets.leading + Self.insets.trailing)
      for (place, index) in shown.enumerated() {
        let button = buttons[index]
        let drawn = Self.titleFont(scale: scales[ObjectIdentifier(button)] ?? 1)
        let title = Double((titles[place] as NSString).size(withAttributes: [.font: drawn]).width)
        let whole = button.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        insets = max(insets, (Double(whole.width) - title).rounded(.up))
      }
      let layout = PromptButtonRows.layout(
        textWidths: titles.map { Double(($0 as NSString).size(withAttributes: [.font: font]).width) },
        width: Double(bounds.width), insets: insets, spacing: 8)
      let room = Double(bounds.width) - insets
      for (place, index) in shown.enumerated() {
        // The system font's tracking changes with its size, so a title
        // shrunk by its width at full size can still be a point too wide:
        // measured again, smaller, until it fits.
        var scale = layout.scales[place]
        while scale < 1, scale > PromptButtonRows.minimumScale,
          Double((titles[place] as NSString).size(withAttributes: [.font: Self.titleFont(scale: scale)]).width)
            .rounded(.up) > room
        {
          scale = max(PromptButtonRows.minimumScale, scale - 0.01)
        }
        let id = ObjectIdentifier(buttons[index])
        scales[id] = scale
        buttons[index].setNeedsUpdateConfiguration()
        let oneLine = Double((titles[place] as NSString).size(withAttributes: [.font: Self.titleFont(scale: scale)]).width)
          .rounded(.up) + insets
        // Only a title wider than a whole row, even shrunk, wraps: a wrapping
        // title's own width follows its button's, so a row it fits could
        // squeeze it and break a word.
        let wraps = oneLine > Double(bounds.width)
        let mode: NSLineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        if buttons[index].configuration?.titleLineBreakMode != mode {
          buttons[index].configuration?.titleLineBreakMode = mode
        }
        let floor = floors[id] ?? buttons[index].widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        floor.priority = UILayoutPriority(999)
        floor.constant = CGFloat(min(oneLine, Double(bounds.width)))
        floor.isActive = true
        floors[id] = floor
      }
      let packing = layout.rows.map { $0.map { shown[$0] } }
      guard packing != packed else { return }
      packed = packing
      rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
      for row in packing {
        let line = UIStackView(arrangedSubviews: row.map { buttons[$0] })
        line.spacing = 8
        rows.addArrangedSubview(line)
      }
      invalidateIntrinsicContentSize()
      super.layoutSubviews()
    }
  }

  /// The questions' scrolling window, which says when its height changes,
  /// however it was changed.
  final class PromptWindow: UIScrollView {
    var onHeight: (() -> Void)?
    private var height: CGFloat = -1

    override func layoutSubviews() {
      super.layoutSubviews()
      guard bounds.height != height else { return }
      height = bounds.height
      onHeight?()
    }
  }

  /// Open WebUI's questions above the queue's line, one at a time, as
  /// Flutter's card asks them: the question's header and its place ("1/2"),
  /// the question, its options (the recommended one first, each with what it
  /// means), the person's own words when the question takes them, what went
  /// wrong if the last answer failed, and Cancel, Prev, Next and Submit.
  /// Plain, in the approval card's language.
  final class ChatPromptQuestionsView: UIView, UITextFieldDelegate {
    var onAnswer: ((String, [ChatPromptAnswerItem]) -> Void)?
    var onDecline: ((String) -> Void)?
    /// The own-words field took the keyboard (true) or let it go (false):
    /// the page gives the card the message box's room meanwhile.
    var onTyping: ((Bool) -> Void)?

    /// The own-words field has the keyboard.
    var typing: Bool { other.isFirstResponder }

    /// Lets the keyboard go (the card is going away).
    func endTyping() {
      if other.isFirstResponder { other.resignFirstResponder() }
    }

    private let header = UILabel()
    private let progress = UILabel()
    private let question = UILabel()
    private let options = UIStackView()
    private let other = UITextField()
    private let scroll = PromptWindow()
    private let body = UIStackView()
    private let problem = UILabel()
    private let cancel = UIButton(configuration: .plain())
    private let back = UIButton(configuration: .plain())
    private let forward = UIButton(configuration: .plain())
    private let submit = UIButton(configuration: .plain())
    private lazy var buttons = PromptButtons([cancel, back, forward, submit])
    private let headerRow = UIStackView()
    private let column = UIStackView()
    /// The window: as tall as what it holds, and shorter when the page has
    /// no more room above the message box (the page caps the card,
    /// `wirePrompt`). Only the window gives way; the rest keeps its height.
    private var scrollHeight: NSLayoutConstraint!

    /// What the window holds, in the order things give way when the room is
    /// short: first the options and the field scroll; then the question
    /// scrolls with them, so the window keeps at least one whole option;
    /// then the header too, with the buttons always below.
    private enum Tier { case options, question, all }
    private var tier = Tier.options
    /// What the window's start was last set for: set again only when one of
    /// these changes, so the person's own scrolling stays.
    private var startedFor: (tier: Tier, height: CGFloat, question: Int, typing: Bool)?
    private var promptId: String?
    private var answers = PromptAnswers([])
    private var deciding = false
    /// What the options were drawn for: they are drawn again only when the
    /// question, its chosen option or the sending changes, not on each
    /// keystroke in the own-words field.
    private struct Drawn: Equatable {
      var index: Int
      var option: Int?
      var deciding: Bool
    }
    private var drawn: Drawn?

    override init(frame: CGRect) {
      super.init(frame: frame)
      header.font = .preferredFont(forTextStyle: .headline)
      header.adjustsFontForContentSizeCategory = true
      header.numberOfLines = 0
      header.accessibilityTraits = .header
      progress.font = .preferredFont(forTextStyle: .footnote)
      progress.adjustsFontForContentSizeCategory = true
      progress.textColor = .secondaryLabel
      progress.setContentHuggingPriority(.required, for: .horizontal)
      progress.setContentCompressionResistancePriority(.required, for: .horizontal)
      question.font = .preferredFont(forTextStyle: .body)
      question.adjustsFontForContentSizeCategory = true
      question.numberOfLines = 0
      // The options' window gives way first; the question only when even
      // one option has no room (the largest text with the keyboard up).
      question.setContentCompressionResistancePriority(UILayoutPriority(760), for: .vertical)
      header.setContentCompressionResistancePriority(UILayoutPriority(760), for: .vertical)
      options.axis = .vertical
      options.alignment = .fill
      other.font = .preferredFont(forTextStyle: .body)
      other.adjustsFontForContentSizeCategory = true
      other.borderStyle = .roundedRect
      other.returnKeyType = .done
      other.delegate = self
      other.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      other.addAction(UIAction { [weak self] _ in self?.typed() }, for: .editingChanged)
      problem.font = .preferredFont(forTextStyle: .footnote)
      problem.adjustsFontForContentSizeCategory = true
      problem.numberOfLines = 0
      problem.textColor = .systemRed
      for button in [cancel, back, forward, submit] {
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      }
      cancel.addAction(UIAction { [weak self] _ in self?.declined() }, for: .primaryActionTriggered)
      back.addAction(UIAction { [weak self] _ in self?.step(forward: false) }, for: .primaryActionTriggered)
      forward.addAction(UIAction { [weak self] _ in self?.step(forward: true) }, for: .primaryActionTriggered)
      submit.addAction(UIAction { [weak self] _ in self?.submitted() }, for: .primaryActionTriggered)
      for view in [header, progress] { headerRow.addArrangedSubview(view) }
      headerRow.axis = .horizontal
      headerRow.alignment = .firstBaseline
      headerRow.spacing = 8
      body.axis = .vertical
      body.spacing = 4
      body.translatesAutoresizingMaskIntoConstraints = false
      for view in [options, other] as [UIView] { body.addArrangedSubview(view) }
      scroll.addSubview(body)
      // The keyboard moves the page's stack inside UIKit's own keyboard
      // animation, which sets this window's frame without this view's own
      // layout running: the window says when its height changes.
      scroll.onHeight = { [weak self] in self?.setNeedsLayout() }
      for view in [headerRow, question, scroll, problem, buttons] { column.addArrangedSubview(view) }
      column.axis = .vertical
      column.spacing = 4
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
        scrollHeight,
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ prompt: ChatPromptDto, deciding: Bool, failed: Bool, strings: ConduitStrings) {
      if prompt.id != promptId {
        promptId = prompt.id
        answers = PromptAnswers(prompt.questions)
        other.text = ""
        drawn = nil
      }
      self.deciding = deciding
      problem.text = strings.errorMessage
      problem.isHidden = !failed
      cancel.configuration?.title = strings.cancel
      cancel.configuration?.baseForegroundColor = .secondaryLabel
      back.configuration?.title = strings.previousLabel
      forward.configuration?.title = strings.nextLabel
      submit.configuration?.title = strings.openWebUiPromptSubmit
      submit.configuration?.showsActivityIndicator = deciding
      other.placeholder = strings.openWebUiPromptAnswerHint
      other.accessibilityLabel = strings.openWebUiPromptOther
      redraw()
    }

    /// The question's own redraw: after a tap, a keystroke or a step.
    private func redraw() {
      guard let current = answers.question else { return }
      header.text = current.header
      progress.text = answers.progress
      progress.isHidden = answers.progress == nil
      question.text = current.question
      let answer = answers.answers[current.id]
      var chosen: Int?
      if case .option(let index) = answer { chosen = index }
      let now = Drawn(index: answers.questionIndex, option: chosen, deciding: deciding)
      if drawn != now {
        if drawn?.index != now.index {
          if case .other(let text) = answer { other.text = text } else { other.text = "" }
        }
        drawn = now
        options.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, option) in current.options.enumerated() {
          options.addArrangedSubview(optionButton(option, index, selected: answers.isSelected(current.id, option: index)))
        }
      }
      // A hidden field would keep the keyboard, and the page its room.
      if !current.allowOther { endTyping() }
      other.isHidden = !current.allowOther
      other.isEnabled = !deciding
      back.isHidden = !answers.canGoPrevious
      forward.isHidden = !answers.hasNext
      forward.isEnabled = answers.canGoNext && !deciding
      back.isEnabled = !deciding
      cancel.isEnabled = !deciding
      submit.isEnabled = answers.complete && !deciding
      buttons.refresh()
      setNeedsLayout()
    }

    private func optionButton(_ option: ChatPromptOptionDto, _ index: Int, selected: Bool) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle")
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
      configuration.imagePadding = 10
      configuration.title = option.label
      configuration.subtitle = option.description.isEmpty ? nil : option.description
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.subtitleLineBreakMode = .byWordWrapping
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
      button.isEnabled = !deciding
      button.accessibilityTraits = selected ? [.button, .selected] : .button
      button.accessibilityLabel = option.label
      button.accessibilityHint = option.description.isEmpty ? nil : option.description
      button.addAction(
        UIAction { [weak self] _ in self?.picked(index) }, for: .primaryActionTriggered)
      return button
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let width = scroll.bounds.width
      guard width > 0 else { return }
      // Sizes are read as laid out: an option's wrapped title and meaning
      // measure true only then (fitting a button reports about one line),
      // and the rows only once the content stack has laid them out too.
      scroll.layoutIfNeeded()
      body.layoutIfNeeded()
      let fits = body.bounds.height
      if scrollHeight.constant != fits {
        scrollHeight.constant = fits
        super.layoutSubviews()
        scroll.layoutIfNeeded()
        body.layoutIfNeeded()
      }
      // The room the card has for the header, the question and the window
      // together, as laid out now (the same whichever of them scroll).
      let gap = column.spacing
      var room = scroll.bounds.height
      if tier != .all { room += headerRow.bounds.height + gap }
      if tier == .options { room += question.bounds.height + gap }
      let headerHeight = headerRow.bounds.height
      let questionHeight = question.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
      let fieldShown = !other.isHidden
      let choices = options.bounds.height + (fieldShown ? body.spacing + other.bounds.height : 0)
      // What the window must hold whole: the field while it is typed in,
      // else the first option.
      let first = options.arrangedSubviews.first?.bounds.height ?? choices
      let must = min(choices, typing && fieldShown ? other.bounds.height : first)
      let wanted: Tier =
        room + 0.5 >= headerHeight + gap + questionHeight + gap + must
        ? .options : room + 0.5 >= headerHeight + gap + must ? .question : .all
      if wanted != tier {
        hold(wanted)
        return
      }
      // The window starts at the own-words field while it is typed in; else
      // with the first option whole in view when it fits, and at its top
      // when not even it does. Set when the window's height, the tier, the
      // question or the typing changes (the keyboard, the message box
      // stepping aside), so a person's own scrolling otherwise stays.
      let window = scroll.bounds.height
      let now = (tier: tier, height: window, question: answers.questionIndex, typing: typing)
      guard
        startedFor.map({
          $0.tier != now.tier || $0.height != now.height || $0.question != now.question || $0.typing != now.typing
        }) ?? true
      else { return }
      startedFor = now
      var start: CGFloat = 0
      if typing && fieldShown {
        let frame = other.convert(other.bounds, to: body)
        start = frame.maxY > window ? min(frame.minY, frame.maxY - window) : 0
      } else if tier != .options, let first = options.arrangedSubviews.first {
        let frame = first.convert(first.bounds, to: body)
        if frame.maxY > window { start = min(frame.minY, frame.maxY - window) }
      }
      // Bounded by the content as laid out now, not by a content size the
      // scroll view has not taken up yet.
      scroll.contentOffset.y = min(max(0, start), max(0, fits - window))
    }

    /// Puts the header and the question where `tier` has them: above the
    /// window, or in it.
    private func hold(_ tier: Tier) {
      self.tier = tier
      startedFor = nil
      for view in [headerRow, question] { view.removeFromSuperview() }
      switch tier {
      case .options:
        column.insertArrangedSubview(headerRow, at: 0)
        column.insertArrangedSubview(question, at: 1)
      case .question:
        column.insertArrangedSubview(headerRow, at: 0)
        body.insertArrangedSubview(question, at: 0)
      case .all:
        body.insertArrangedSubview(headerRow, at: 0)
        body.insertArrangedSubview(question, at: 1)
      }
      setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
      drawn = nil
      redraw()
    }

    // MARK: The person's answers

    private func picked(_ index: Int) {
      guard let current = answers.question, !deciding else { return }
      if other.isFirstResponder { other.resignFirstResponder() }
      answers.selectOption(current.id, index)
      redraw()
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      guard let current = answers.question else { return }
      answers.selectOther(current.id, textField.text ?? "")
      redraw()
      // The window starts at the field once the page has made room
      // (`layoutSubviews`).
      startedFor = nil
      onTyping?(true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
      startedFor = nil
      onTyping?(false)
      setNeedsLayout()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      textField.resignFirstResponder()
      return true
    }

    private func typed() {
      guard let current = answers.question else { return }
      answers.updateOther(current.id, other.text ?? "")
      redraw()
    }

    private func step(forward: Bool) {
      if forward { answers.next() } else { answers.previous() }
      redraw()
      UIAccessibility.post(notification: .layoutChanged, argument: header)
    }

    private func submitted() {
      guard let promptId, answers.complete, !deciding else { return }
      other.resignFirstResponder()
      onAnswer?(promptId, answers.submission)
    }

    private func declined() {
      guard let promptId, !deciding else { return }
      other.resignFirstResponder()
      onDecline?(promptId)
    }
  }
#endif
