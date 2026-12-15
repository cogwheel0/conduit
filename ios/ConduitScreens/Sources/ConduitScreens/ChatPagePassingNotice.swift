#if os(iOS)
  import UIKit

  /// The composer's notices (a draft that could not be saved, with Retry; a
  /// permission refused, with Open Settings) pass in the capsule over the
  /// message box, as Flutter's page shows them in a snack bar: nothing is
  /// presented, so the message box keeps the keyboard and the caret, and
  /// typing goes on. VoiceOver hears the words once without its focus
  /// moving, and the action is a button in the capsule while it shows.
  extension ChatPageContentController {
    /// How long a notice passes, as Flutter's snack bar; one with an action
    /// longer, to reach it.
    private static let passes: TimeInterval = 4
    private static let passesWithAction: TimeInterval = 8

    /// A newer notice from the composer: shown in the capsule, heard once
    /// (not again for the same words, as a failure on every keystroke
    /// would), and gone when its time is up.
    func sayPassing() {
      noticeTimer?.invalidate()
      noticeTimer = nil
      showStatus()
      guard let passing = notices.passing else {
        noticeHeard = nil
        return
      }
      if passing.text != noticeHeard {
        noticeHeard = passing.text
        UIAccessibility.post(notification: .announcement, argument: passing.text)
      }
      schedulePassing(passing.revision, after: passing.action == nil ? Self.passes : Self.passesWithAction)
    }

    private func schedulePassing(_ revision: Int?, after delay: TimeInterval) {
      let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.passingEnded(revision) }
      }
      RunLoop.main.add(timer, forMode: .common)
      noticeTimer = timer
    }

    /// Its time is up, unless VoiceOver is on it: it stays while it is.
    private func passingEnded(_ revision: Int?) {
      if noticeBar.action.accessibilityElementIsFocused() || noticeBar.label.accessibilityElementIsFocused() {
        schedulePassing(revision, after: 2)
        return
      }
      noticeTimer = nil
      notices.dismiss(revision: revision)
      if notices.passing == nil { noticeHeard = nil }
      showStatus()
    }

    /// The action pressed: handed to the app once, and the notice goes. The
    /// message box keeps the keyboard.
    func noticeActed() {
      guard let revision = notices.act() else { return }
      noticeTimer?.invalidate()
      noticeTimer = nil
      noticeHeard = nil
      handOff?(.composerNoticeAction(revision))
      showStatus()
    }
  }

  /// The capsule over the message box: the chat's state or dictation's,
  /// hugging its few words in the middle, or the composer's passing notice,
  /// a sentence across the page's width with its action (Retry) beside it,
  /// or under it (wrapping, if it must) when beside would leave the words
  /// too narrow. It is never taller than [maximumHeight]: past that the
  /// words scroll inside it, and it flashes its scroll bar to say so.
  final class ChatNoticeCapsule: UIVisualEffectView {
    let label = UILabel()
    let action = UIButton(configuration: .plain())
    var onAction: (() -> Void)?
    /// A finite default: Auto Layout misreads an infinite constant.
    var maximumHeight: CGFloat = 10_000 {
      didSet { if cap.constant != maximumHeight { cap.constant = maximumHeight } }
    }
    /// The words, scrolling when the capsule is at its cap.
    let words = UIScrollView()
    private let row = UIStackView()
    private var cap: NSLayoutConstraint!
    private var flashedFor: String?
    private var across: NSLayoutConstraint?
    private var wide = false

    init() {
      super.init(effect: UIBlurEffect(style: .systemThinMaterial))
      layer.cornerRadius = 14
      layer.cornerCurve = .continuous
      clipsToBounds = true
      label.numberOfLines = 0
      label.textAlignment = .center
      label.font = .preferredFont(forTextStyle: .footnote)
      label.adjustsFontForContentSizeCategory = true
      label.translatesAutoresizingMaskIntoConstraints = false
      words.addSubview(label)
      words.showsHorizontalScrollIndicator = false
      words.setContentHuggingPriority(.defaultLow, for: .horizontal)
      // As tall as the words, unless the cap says less.
      let fit = words.heightAnchor.constraint(equalTo: label.heightAnchor)
      fit.priority = UILayoutPriority(700)
      NSLayoutConstraint.activate([
        fit,
        label.topAnchor.constraint(equalTo: words.contentLayoutGuide.topAnchor),
        label.bottomAnchor.constraint(equalTo: words.contentLayoutGuide.bottomAnchor),
        label.leadingAnchor.constraint(equalTo: words.frameLayoutGuide.leadingAnchor),
        label.trailingAnchor.constraint(equalTo: words.frameLayoutGuide.trailingAnchor),
      ])
      action.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        // The footnote style's size at the text size, as the words, bold.
        attributes.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold)
        return attributes
      }
      action.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0)
      action.contentHorizontalAlignment = .trailing
      action.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      action.setContentHuggingPriority(.required, for: .horizontal)
      action.setContentCompressionResistancePriority(.required, for: .horizontal)
      action.setContentCompressionResistancePriority(.required, for: .vertical)
      action.isHidden = true
      action.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .primaryActionTriggered)
      row.addArrangedSubview(words)
      row.addArrangedSubview(action)
      row.alignment = .center
      row.spacing = 4
      row.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(row)
      cap = heightAnchor.constraint(lessThanOrEqualToConstant: maximumHeight)
      NSLayoutConstraint.activate([
        cap,
        row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
        row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
        row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
        row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `text` in the capsule (nil: it goes), with `action` as its button;
    /// `wide` for the composer's sentence, across the width it is given.
    func show(_ text: String?, action title: String?, wide: Bool) {
      label.text = text
      if text != flashedFor { words.contentOffset = .zero }
      action.configuration?.title = title
      if action.isHidden != (title == nil) { action.isHidden = title == nil }
      self.wide = wide
      label.textAlignment = wide ? .natural : .center
      across?.isActive = wide
      setNeedsLayout()
    }

    override func didMoveToSuperview() {
      super.didMoveToSuperview()
      across?.isActive = false
      across = superview.map { widthAnchor.constraint(equalTo: $0.widthAnchor) }
      across?.isActive = wide
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      // The action under the words, at the trailing edge, when beside them
      // it would take more than a third of the row; else beside them.
      let room = bounds.width - 24
      let title = (action.configuration?.title ?? "") as NSString
      let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold)
      let oneLine = title.size(withAttributes: [.font: font]).width.rounded(.up) + 8
      let under = !action.isHidden && room > 0 && oneLine > room / 3
      let axis: NSLayoutConstraint.Axis = under ? .vertical : .horizontal
      // Beside the words its title is one line; under them it may wrap, a
      // title wider than the capsule (at the largest sizes) whole on two.
      let mode: NSLineBreakMode = under ? .byWordWrapping : .byClipping
      if action.configuration?.titleLineBreakMode != mode { action.configuration?.titleLineBreakMode = mode }
      if row.axis != axis {
        row.axis = axis
        row.alignment = under ? .fill : .center
        super.layoutSubviews()
      }
      // At the cap the words scroll: the bar flashes once for each notice.
      if words.contentSize.height > words.bounds.height + 1, label.text != flashedFor, window != nil {
        flashedFor = label.text
        DispatchQueue.main.async { [weak self] in self?.words.flashScrollIndicators() }
      }
    }
  }
#endif
