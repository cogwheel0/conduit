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

#if os(iOS)
  import ConduitStrings
  import UIKit

  /// Open WebUI's questions above the queue's line, one at a time, as
  /// Flutter's card asks them: the question's header and its place ("1/2"),
  /// the question, its options (the recommended one first, each with what it
  /// means), the person's own words when the question takes them, what went
  /// wrong if the last answer failed, and Cancel, Prev, Next and Submit.
  /// Plain, in the approval card's language.
  final class ChatPromptQuestionsView: UIView, UITextFieldDelegate {
    var onAnswer: ((String, [ChatPromptAnswerItem]) -> Void)?
    var onDecline: ((String) -> Void)?

    private let header = UILabel()
    private let progress = UILabel()
    private let question = UILabel()
    private let options = UIStackView()
    private let other = UITextField()
    private let scroll = UIScrollView()
    private let body = UIStackView()
    private let problem = UILabel()
    private let buttons = UIStackView()
    private let cancel = UIButton(configuration: .plain())
    private let back = UIButton(configuration: .plain())
    private let forward = UIButton(configuration: .plain())
    private let submit = UIButton(configuration: .plain())
    private var scrollHeight: NSLayoutConstraint!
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
      let top = UIStackView(arrangedSubviews: [header, progress])
      top.axis = .horizontal
      top.alignment = .firstBaseline
      top.spacing = 8
      body.axis = .vertical
      body.spacing = 4
      body.translatesAutoresizingMaskIntoConstraints = false
      for view in [question, options, other] as [UIView] { body.addArrangedSubview(view) }
      scroll.addSubview(body)
      buttons.spacing = 8
      for view in [UIView(), cancel, back, forward, submit] { buttons.addArrangedSubview(view) }
      let column = UIStackView(arrangedSubviews: [top, scroll, problem, buttons])
      column.axis = .vertical
      column.spacing = 4
      column.translatesAutoresizingMaskIntoConstraints = false
      addSubview(column)
      scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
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
      other.isHidden = !current.allowOther
      other.isEnabled = !deciding
      // The buttons go under each other at the largest text sizes.
      buttons.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
      buttons.alignment = buttons.axis == .vertical ? .leading : .fill
      buttons.arrangedSubviews.first?.isHidden = buttons.axis == .vertical
      back.isHidden = !answers.canGoPrevious
      forward.isHidden = !answers.hasNext
      forward.isEnabled = answers.canGoNext && !deciding
      back.isEnabled = !deciding
      cancel.isEnabled = !deciding
      submit.isEnabled = answers.complete && !deciding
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
      // As tall as the question and its choices, up to two fifths of the
      // screen, then it scrolls: Cancel and Submit stay in reach at the
      // largest text sizes.
      let screen = window?.windowScene?.screen.bounds.height ?? 800
      let fits = body.systemLayoutSizeFitting(
        CGSize(width: scroll.bounds.width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
      ).height
      let height = min(fits, screen * 0.4)
      if scrollHeight.constant != height {
        scrollHeight.constant = height
        super.layoutSubviews()
      }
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
