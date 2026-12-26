#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  // MARK: Changed files

  /// A Hermes reply's changed files, as Flutter's card lists them but plain:
  /// "3 files changed" with every file's added and removed lines, then up to
  /// six files, each opening its diff, then "N more files". Its rows are made
  /// once and only take text after, so a recycled cell makes no views.
  final class ChangedFilesBlock: UIStackView {
    private let title = PageItemCell.label(.footnote, .label)
    private let totals = UILabel()
    private let header = UIStackView()
    private let rows = (0..<ChangedFiles.listed).map { _ in ChangedFileRow() }
    private let more = MoreFilesRow()

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      alignment = .fill
      totals.adjustsFontForContentSizeCategory = true
      totals.setContentHuggingPriority(.required, for: .horizontal)
      totals.setContentCompressionResistancePriority(.required, for: .horizontal)
      header.addArrangedSubview(title)
      header.addArrangedSubview(totals)
      header.spacing = 8
      header.alignment = .firstBaseline
      header.isLayoutMarginsRelativeArrangement = true
      header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 2, trailing: 0)
      header.isAccessibilityElement = true
      addArrangedSubview(header)
      for row in rows { addArrangedSubview(row) }
      addArrangedSubview(more)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(
      _ files: [ChangedFileDto], workingDirectory: String?, strings: ConduitStrings, open: @escaping (Int) -> Void
    ) {
      let sum = ChangedFiles.totals(files)
      title.font = UIFont.preferredFont(forTextStyle: .footnote).styled(.traitBold)
      title.text = strings.hermesChangedFiles(count: files.count)
      totals.attributedText = LineCounts.text(added: sum.added, removed: sum.removed)
      header.accessibilityLabel =
        "\(strings.hermesChangedFiles(count: files.count)), \(strings.hermesDiffLineCounts(added: sum.added, removed: sum.removed))"
      for (index, row) in rows.enumerated() {
        row.isHidden = index >= files.count
        guard index < files.count else { continue }
        row.show(files[index], workingDirectory: workingDirectory, strings: strings) { open(index) }
      }
      let left = files.count - ChangedFiles.listed
      more.isHidden = left <= 0
      if left > 0 { more.show(strings.hermesChangedFilesMore(count: left)) { open(ChangedFiles.listed) } }
    }
  }

  /// `+12 −4` in green and red, monospaced: the signs say which is which
  /// without the colours.
  enum LineCounts {
    static func text(added: Int, removed: Int) -> NSAttributedString {
      let font = UIFont.preferredFont(forTextStyle: .footnote).monospaced()
      let text = NSMutableAttributedString(
        string: "+\(added)", attributes: [.font: font, .foregroundColor: UIColor.systemGreen])
      text.append(
        NSAttributedString(string: " \u{2212}\(removed)", attributes: [.font: font, .foregroundColor: UIColor.systemRed]))
      return text
    }
  }

  /// One changed file: its name, the folders it is in, its counts and a
  /// chevron; a tap opens its diff.
  private final class ChangedFileRow: TapRow {
    private let name = PageItemCell.label(.body, .label)
    private let folder = PageItemCell.label(.footnote, .secondaryLabel)
    private let counts = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))

    override init(frame: CGRect) {
      super.init(frame: frame)
      counts.adjustsFontForContentSizeCategory = true
      chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
      chevron.tintColor = .tertiaryLabel
      for view in [counts, chevron] {
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
      }
      let words = UIStackView(arrangedSubviews: [name, folder])
      words.axis = .vertical
      let line = UIStackView(arrangedSubviews: [words, counts, chevron])
      line.spacing = 8
      line.alignment = .center
      line.isUserInteractionEnabled = false
      line.translatesAutoresizingMaskIntoConstraints = false
      addSubview(line)
      NSLayoutConstraint.activate([
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        line.topAnchor.constraint(equalTo: topAnchor, constant: 4),
        line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        line.leadingAnchor.constraint(equalTo: leadingAnchor),
        line.trailingAnchor.constraint(equalTo: trailingAnchor),
      ])
      wrapForTextSize()
      isAccessibilityElement = true
      accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      wrapForTextSize()
    }

    /// One line each, cut in the middle so a name keeps its extension and a
    /// folder both ends; whole at the largest text sizes.
    private func wrapForTextSize() {
      let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      for label in [name, folder] {
        label.numberOfLines = large ? 0 : 1
        label.lineBreakMode = large ? .byCharWrapping : .byTruncatingMiddle
      }
    }

    func show(_ file: ChangedFileDto, workingDirectory: String?, strings: ConduitStrings, tap: @escaping () -> Void) {
      self.tap = tap
      let named = file.path.isEmpty ? strings.hermesDiffUnnamedFile : ChangedFiles.name(file.path)
      name.text = named
      folder.text = ChangedFiles.folder(ChangedFiles.shownPath(file.path, workingDirectory: workingDirectory))
      folder.isHidden = folder.text?.isEmpty ?? true
      counts.attributedText = LineCounts.text(added: file.added, removed: file.removed)
      accessibilityLabel = ChangedFiles.spoken(
        file.path, workingDirectory: workingDirectory, unnamed: strings.hermesDiffUnnamedFile,
        counts: strings.hermesDiffLineCounts(added: file.added, removed: file.removed))
    }
  }

  /// "2 more files": opens the diff at the first file not listed.
  private final class MoreFilesRow: TapRow {
    private let text = PageItemCell.label(.footnote, .tintColor)

    override init(frame: CGRect) {
      super.init(frame: frame)
      text.isUserInteractionEnabled = false
      text.translatesAutoresizingMaskIntoConstraints = false
      addSubview(text)
      NSLayoutConstraint.activate([
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
        text.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        text.centerYAnchor.constraint(equalTo: centerYAnchor),
        text.leadingAnchor.constraint(equalTo: leadingAnchor),
        text.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      ])
      isAccessibilityElement = true
      accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ words: String, tap: @escaping () -> Void) {
      self.tap = tap
      text.text = words
      accessibilityLabel = words
    }
  }

  // MARK: Compaction

  /// An Open WebUI compaction's summary, opened under its line: the model's
  /// own words as plain text, selectable, never a link.
  final class SummaryText: UITextView {
    override init(frame: CGRect, textContainer: NSTextContainer?) {
      super.init(frame: frame, textContainer: textContainer)
      isEditable = false
      isSelectable = true
      isScrollEnabled = false
      dataDetectorTypes = []
      backgroundColor = .clear
      textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 6, right: 0)
      self.textContainer.lineFragmentPadding = 0
      font = .preferredFont(forTextStyle: .subheadline)
      adjustsFontForContentSizeCategory = true
      textColor = .secondaryLabel
      // The transcript alone answers a tap on the status bar.
      scrollsToTop = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

  }

  /// A command's output, as the program printed it, in a fixed width: as tall
  /// as it is up to `maxHeight`, past which it scrolls on its own, so the
  /// answer below stays in reach. Output up to
  /// `ServerWrittenRows.outputLaidOutWhole` characters is laid out whole and
  /// sized to fit; a longer one is a scrolling text view, which lays out only
  /// the part on screen (TextKit 2), so opening it costs what shows. A drag
  /// that starts at its top or bottom edge, outward, moves the transcript.
  final class CommandOutput: UIView {
    /// The tallest it grows, as the Mac's output boxes.
    static let maxHeight: CGFloat = 320
    private let scroll = EdgeScrollView()
    private let whole = SummaryText(frame: .zero, textContainer: nil)
    private let long = EdgeTextView(frame: .zero, textContainer: nil)
    private var wholeLayout: [NSLayoutConstraint] = []
    private var longLayout: [NSLayoutConstraint] = []

    override init(frame: CGRect) {
      super.init(frame: frame)
      setFont()
      long.isEditable = false
      long.dataDetectorTypes = []
      long.backgroundColor = .clear
      long.textColor = .secondaryLabel
      long.adjustsFontForContentSizeCategory = true
      long.textContainerInset = whole.textContainerInset
      long.textContainer.lineFragmentPadding = 0
      // The transcript alone answers a tap on the status bar.
      for view in [scroll, long] as [UIScrollView] { view.scrollsToTop = false }
      for view in [scroll, whole, long] as [UIView] { view.translatesAutoresizingMaskIntoConstraints = false }
      addSubview(scroll)
      scroll.addSubview(whole)
      addSubview(long)
      let fits = scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: whole.heightAnchor)
      fits.priority = .defaultHigh
      wholeLayout = [
        scroll.topAnchor.constraint(equalTo: topAnchor),
        scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: Self.maxHeight),
        fits,
        whole.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        whole.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        whole.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
        whole.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
        whole.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
      ]
      longLayout = [
        long.topAnchor.constraint(equalTo: topAnchor),
        long.bottomAnchor.constraint(equalTo: bottomAnchor),
        long.leadingAnchor.constraint(equalTo: leadingAnchor),
        long.trailingAnchor.constraint(equalTo: trailingAnchor),
        long.heightAnchor.constraint(equalToConstant: Self.maxHeight),
      ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.legibilityWeight != traitCollection.legibilityWeight { setFont() }
    }

    /// The subheadline style's size in a fixed width, scaled with Dynamic
    /// Type from its standard size.
    private func setFont() {
      let standard = UIFont.preferredFont(
        forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
      let font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: standard.monospaced())
      whole.font = font
      long.font = font
    }

    func show(_ output: String) {
      let isLong = ServerWrittenRows.outputScrollsLazily(output)
      NSLayoutConstraint.deactivate(isLong ? wholeLayout : longLayout)
      NSLayoutConstraint.activate(isLong ? longLayout : wholeLayout)
      scroll.isHidden = isLong
      long.isHidden = !isLong
      let shown: UIScrollView = isLong ? long : scroll
      let view: UITextView = isLong ? long : whole
      (isLong ? whole : long).text = nil
      // The same output shown again (a reconfigured cell) keeps its place.
      guard view.text != output else { return }
      view.text = output
      shown.contentOffset = CGPoint(x: 0, y: -shown.adjustedContentInset.top)
    }

    /// Whether `scroll`'s pan, about to begin, drags outward from the edge it
    /// rests at: the transcript around it takes that drag instead.
    fileprivate static func dragsPastEdge(_ scroll: UIScrollView, _ gesture: UIGestureRecognizer) -> Bool {
      guard gesture === scroll.panGestureRecognizer else { return false }
      let velocity = scroll.panGestureRecognizer.velocity(in: scroll)
      guard abs(velocity.y) > abs(velocity.x) else { return false }
      let inset = scroll.adjustedContentInset
      let atTop = scroll.contentOffset.y <= -inset.top + 0.5
      let atBottom = scroll.contentOffset.y >= scroll.contentSize.height - scroll.bounds.height + inset.bottom - 0.5
      return (velocity.y > 0 && atTop) || (velocity.y < 0 && atBottom)
    }

    private final class EdgeScrollView: UIScrollView {
      override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        !CommandOutput.dragsPastEdge(self, gesture) && super.gestureRecognizerShouldBegin(gesture)
      }
    }

    private final class EdgeTextView: UITextView {
      override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        !CommandOutput.dragsPastEdge(self, gesture) && super.gestureRecognizerShouldBegin(gesture)
      }
    }
  }

  // MARK: Embeds

  /// An HTML or web page embed a tool returned, plain: what it is, where a
  /// web page is from (its address, host first, so the person knows what
  /// loads before it does), and Open Preview, which shows it in a sheet. Its
  /// views are made once; a recycled cell only sets their text.
  final class EmbedCard: UIStackView {
    private let title = PageItemCell.label(.footnote, .label)
    private let detail = PageItemCell.label(.footnote, .secondaryLabel)
    private let words = UIStackView()
    private let open = UIButton(configuration: .plain())
    private var tap: (() -> Void)?
    private var isAddress = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      alignment = .leading
      words.axis = .vertical
      words.spacing = 2
      words.isLayoutMarginsRelativeArrangement = true
      words.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 0, trailing: 0)
      words.addArrangedSubview(title)
      words.addArrangedSubview(detail)
      words.isAccessibilityElement = true
      var configuration = UIButton.Configuration.plain()
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
      open.configuration = configuration
      open.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      open.addAction(UIAction { [weak self] _ in self?.tap?() }, for: .primaryActionTriggered)
      addArrangedSubview(words)
      addArrangedSubview(open)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      wrapForTextSize()
    }

    /// An address on one line, cut in the middle so its host and its end
    /// both show; whole at the largest text sizes.
    private func wrapForTextSize() {
      let whole = !isAddress || traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      detail.numberOfLines = whole ? 0 : 1
      detail.lineBreakMode = whole ? (isAddress ? .byCharWrapping : .byWordWrapping) : .byTruncatingMiddle
    }

    func show(_ embed: EmbedDto, tool: Bool, strings: ConduitStrings, open action: @escaping () -> Void) {
      tap = action
      isAddress = embed.kind == .url
      title.font = UIFont.preferredFont(forTextStyle: .footnote).styled(.traitBold)
      title.text = tool ? strings.toolCallEmbeddedOutput : strings.embedPreviewTitle
      detail.text =
        isAddress
        ? EmbedAddress.shown(embed.source ?? "")
        : tool ? strings.toolCallEmbeddedOutputDescription : strings.embedPreviewDescription
      wrapForTextSize()
      words.accessibilityLabel = [title.text, detail.text].compactMap { $0 }.joined(separator: ", ")
      open.configuration?.title = strings.openPreview
    }
  }

  /// A page the answer made, by the name the model gave it: a line like a
  /// tool's, in the text's own ink on a full-height target, as it leads to
  /// something of the answer's.
  final class ArtifactLine: TapRow {
    private let text = PageItemCell.label(.subheadline, .label)

    override init(frame: CGRect) {
      super.init(frame: frame)
      let views = ["macwindow", "chevron.forward"].map { name in
        let view = UIImageView(image: UIImage(systemName: name))
        view.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        view.tintColor = .secondaryLabel
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
      }
      text.lineBreakMode = .byTruncatingTail
      text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      let stack = UIStackView(arrangedSubviews: [views[0], text, views[1]])
      stack.axis = .horizontal
      stack.spacing = 6
      stack.alignment = .center
      stack.isUserInteractionEnabled = false
      stack.translatesAutoresizingMaskIntoConstraints = false
      addSubview(stack)
      NSLayoutConstraint.activate([
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
        stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        stack.leadingAnchor.constraint(equalTo: leadingAnchor),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      ])
      isAccessibilityElement = true
      accessibilityTraits = .button
      wrapForTextSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      wrapForTextSize()
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      wrapForTextSize()
    }

    private func wrapForTextSize() {
      text.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 2 : 1
    }

    func show(_ artifact: MadeArtifactDto, strings: ConduitStrings, open action: @escaping () -> Void) {
      tap = action
      let title = artifact.title.isEmpty ? strings.artifactUntitled : artifact.title
      text.text = title
      accessibilityLabel = "\(title), \(strings.htmlFilePage)"
    }
  }

  extension UIFont {
    /// This text style's font in another face, following the text size.
    func styled(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
      let font = fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: 0) } ?? self
      guard UIAccessibility.isBoldTextEnabled else { return font }
      return font.weighted(traits.contains(.traitBold) ? BoldText.heading : BoldText.regular)
    }

    /// This text style's font, monospaced, following the text size.
    func monospaced() -> UIFont {
      let font = fontDescriptor.withDesign(.monospaced).map { UIFont(descriptor: $0, size: 0) } ?? self
      return UIAccessibility.isBoldTextEnabled ? font.weighted(BoldText.regular) : font
    }
  }
#endif
