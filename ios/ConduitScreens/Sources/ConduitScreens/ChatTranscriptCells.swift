#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// One item of the chat page's transcript. A cell keeps one content view
  /// per kind it has shown, so a recycled cell sets text rather than build
  /// views; a chunk's text views let go of their text out of view.
  final class PageItemCell: UICollectionViewListCell {
    struct Actions {
      var toggle: (String) -> Void
      var stepAside: () -> Void
      var copy: () -> Void
      var share: (UIView?) -> Void
      var selectText: () -> Void
      var version: (Int) -> Void
      var openSource: (URL) -> Void
      /// A message's file: Quick Look, the standard page, or nothing
      /// (`ChatFileWay`); and whether it is arriving.
      var openFile: (ChatFileDto) -> Void
      var fileOpening: (ChatFileDto) -> Bool
      var regenerate: () -> Void
      var followUp: (String) -> Void
      /// A question's menu as the rule offers it now.
      var questionMenu: () -> [UserMessageAction]
      var edit: () -> Void
      var delete: () -> Void
      var readAloud: () -> Void
      var stopReadAloud: () -> Void
      /// The usage popover, pointing at the control that asked.
      var usage: (UIView?) -> Void
      /// A queued answer's button.
      var queued: (QueuedAnswerAction) -> Void
      var queuedBusy: () -> Bool
      /// A changed file's diff, in a sheet that steps through all of them.
      var openDiff: ([ChangedFileDto], Int) -> Void
      /// The directory a changed file is listed from, when Hermes said.
      var workingDirectory: () -> String?
      /// An HTML or web page embed, in a sheet; a tool call's or not.
      var openEmbed: (SheetEmbed) -> Void
      /// An opened sub-agent report's Thread: its own chat, by its id.
      var openThread: (String) -> Void
      /// A Compare Models answer's column, by the answer it shows; Stop
      /// This Response, by the answer it stops; Merge and Stop Merging.
      var showColumn: (String) -> Void
      var stopAnswer: (String) -> Void
      var merge: () -> Void
      var stopMerge: () -> Void
      /// Retry Without Reasoning Effort, Fork, Branch from Here, Undo Last Turn.
      var history: (AnswerAction) -> Void
    }

    /// The gap above a question's bubble within its item.
    static let questionGap: CGFloat = 14

    private(set) var item: TranscriptItem?
    private(set) var released = false
    var rightToLeft = false
    private var body: UIView?
    private var views: [String: UIView] = [:]
    /// The height a chunk's layout last asked its cell for, asked once.
    private var askedHeight: CGFloat?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func view<V: UIView>(_ key: String, _ make: () -> V) -> V {
      if let view = views[key] as? V { return view }
      let view = make()
      views[key] = view
      return view
    }

    func show(
      _ item: TranscriptItem, row: TranscriptRow?, renderer: ChunkRenderer, context: ChunkContext,
      open: Bool, actions: Actions
    ) {
      released = false
      self.item = item
      askedHeight = nil
      let words = TranscriptWords(context.strings)
      // T3 Code's gaps: 7 after a question, more before a new turn, little
      // inside one.
      var top: CGFloat = 2
      var bottom: CGFloat = 2
      switch item.content {
      case .chunk(let text, let settled):
        let chunk = view("chunk", ChunkView.init)
        chunk.context = context
        install(chunk)
        chunk.onLaidOut = { [weak self] needed in self?.chunkLaidOut(needing: needed) }
        chunk.show(renderer.segments(text, settled: settled), chunk: text, settled: settled, renderer: renderer)
      case .question(let text):
        top = Self.questionGap
        bottom = 5
        let bubble = view("question", QuestionBubble.init)
        bubble.show(text, rightToLeft: rightToLeft, actions: actions, strings: context.strings)
        install(bubble)
      case .questionFiles(let files):
        top = 14
        let strip = view("files", FileStrip.init)
        strip.show(
          files, trailing: true, actions: actions, strings: context.strings,
          menu: row.map { $0.kind == .question && $0.parts.isEmpty } ?? false)
        install(strip)
      case .held:
        let label = view("held", CaptionLabel.init)
        label.show(symbol: "clock", text: context.strings.chatHeldMessageWaiting, trailing: true)
        install(label)
      case .notSent(let reason):
        let label = view("notSent", CaptionLabel.init)
        label.showError(
          reason == .notReady ? context.strings.nativeChatPageNotSent : words.notSent(reason),
          aside: reason.opensStandardPage ? context.strings.nativeChatPageStepAside : nil, actions: actions)
        install(label)
      case .header(let name):
        top = 10
        let label = view("header", CaptionLabel.init)
        label.show(symbol: nil, text: name, trailing: false)
        label.accessibilityTraits = .header
        install(label)
      case .block(let block, let isOpen):
        switch block.kind {
        case .error:
          let label = view("error", CaptionLabel.init)
          label.showError(words.error(block), aside: block.hermesError == nil ? nil : context.strings.nativeChatPageStepAside, actions: actions)
          install(label)
        case .files:
          let strip = view("files", FileStrip.init)
          strip.show(block.files ?? [], trailing: false, actions: actions, strings: context.strings)
          install(strip)
        case .changedFiles:
          let files = block.changedFiles ?? []
          let list = view("changedFiles", ChangedFilesBlock.init)
          list.show(files, workingDirectory: actions.workingDirectory(), strings: context.strings) { index in
            actions.openDiff(files, index)
          }
          install(list)
        default:
          let line = view("line", DisclosureLine.init)
          line.show(
            title: words.title(block), symbol: Self.symbol(block),
            opens: TranscriptItems.opens(block), open: isOpen, pending: block.pending == true,
            failed: block.kind == .compaction && block.isError == true,
            whole: Self.saysLeftOut(block), strings: context.strings
          ) { actions.toggle(item.id) }
          install(line)
        }
      case .blockBody(let block) where block.kind == .compaction:
        let summary = view("summary") { SummaryText(frame: .zero, textContainer: nil) }
        summary.text = block.summary
        install(summary)
      // A timer's prompt, as written.
      case .blockBody(let block) where ServerWrittenRows.isTimer(block):
        let summary = view("summary") { SummaryText(frame: .zero, textContainer: nil) }
        summary.text = block.body
        install(summary)
      // A command's output, as the program printed it, in a fixed width.
      case .blockBody(let block) where ServerWrittenRows.isCommand(block):
        let output = view("output", CommandOutput.init)
        output.show(words.processOutput(block))
        install(output)
      case .blockBody(let block):
        let box = view("body", CodeBox.init)
        box.show(title: nil, text: words.body(block), copy: context.strings.copy)
        install(box)
      case .thread(let chat):
        let line = view("thread", ThreadLine.init)
        line.show(context.strings.thread) { actions.openThread(chat) }
        install(line)
      case .aside(let aside):
        let line = view("aside", AsideLine.init)
        line.show(words.aside(aside), strings: context.strings, tap: actions.stepAside)
        install(line)
      case .columns(let columns):
        top = 6
        let strip = view("columns", ColumnStrip.init)
        strip.show(columns, strings: context.strings, select: actions.showColumn, stop: actions.stopAnswer)
        install(strip)
      case .merged(let running):
        let line = view("line", DisclosureLine.init)
        line.show(
          title: context.strings.chatMergedResponseTitle, symbol: "arrow.triangle.merge", opens: false, open: false,
          pending: running, strings: context.strings, tap: {})
        install(line)
      case .embed(let embed, let tool):
        let card = view("embed", EmbedCard.init)
        card.show(embed, tool: tool, strings: context.strings) { actions.openEmbed(.embed(embed, tool: tool)) }
        install(card)
      case .artifact(let artifact):
        let line = view("artifact", ArtifactLine.init)
        line.show(artifact, strings: context.strings) { actions.openEmbed(.artifact(artifact)) }
        install(line)
      case .queued(let queued):
        top = 6
        bottom = 8
        let block = view("queued", QueuedAnswerView.init)
        block.show(
          queued, busy: actions.queuedBusy(), strings: context.strings, act: actions.queued)
        install(block)
      case .thinking:
        let line = view("line", DisclosureLine.init)
        line.show(
          title: context.strings.thinking, symbol: "sparkles", opens: false, open: false, pending: true,
          strings: context.strings, tap: {})
        install(line)
      case .bar:
        top = 4
        bottom = 12
        let bar = view("bar", ActionBar.init)
        bar.show(item.content, row: row, strings: context.strings, actions: actions)
        install(bar)
      case .followUps(let suggestions):
        bottom = 12
        let list = view("followUps", FollowUpList.init)
        list.show(suggestions, tap: actions.followUp)
        install(list)
      }
      contentView.directionalLayoutMargins = NSDirectionalEdgeInsets(
        top: top, leading: 16, bottom: bottom, trailing: 16)
    }

    /// Whether its chunk's segment `index` shows as a picture.
    func drawn(_ index: Int) -> Bool { (body as? ChunkView)?.drawn(index) ?? false }

    func showOlder(title: String, loading: Bool, tap: @escaping () -> Void) {
      released = false
      item = nil
      let button = view("older", UIButton.init)
      var configuration = UIButton.Configuration.plain()
      configuration.title = title
      configuration.showsActivityIndicator = loading
      button.configuration = configuration
      // The same identifier replaces the action a reused cell had.
      button.addAction(
        UIAction(identifier: UIAction.Identifier("older")) { _ in tap() }, for: .primaryActionTriggered)
      install(button)
      contentView.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)
      speakControlsOnly()
    }

    /// A chunk is as tall as its pieces at the width it gets: worked out
    /// from its layouts, never by Auto Layout.
    override func preferredLayoutAttributesFitting(
      _ attributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
      guard case .chunk? = item?.content, let chunk = body as? ChunkView,
        let fitted = attributes.copy() as? UICollectionViewLayoutAttributes
      else { return super.preferredLayoutAttributesFitting(attributes) }
      let width = attributes.size.width
      let margins = contentView.directionalLayoutMargins
      let sides = Self.sides[width] ?? margins.leading + margins.trailing
      fitted.size.height = margins.top + margins.bottom + chunk.height(for: width - sides)
      return fitted
    }

    /// How much narrower a chunk was than its cell, by the cell's width, as
    /// layout found it: the safe area can widen the margins.
    private static var sides: [CGFloat: CGFloat] = [:]

    /// A layout found the chunk needs another height (its text grew, or it
    /// got another width than it was sized for): the cell asks to be sized
    /// again, once for each height.
    private func chunkLaidOut(needing height: CGFloat) {
      guard let chunk = body as? ChunkView, bounds.width > 0 else { return }
      let sides = bounds.width - chunk.bounds.width
      if Self.sides[bounds.width] != sides {
        if Self.sides.count > 16 { Self.sides = [:] }
        Self.sides[bounds.width] = sides
      }
      guard abs(height - chunk.bounds.height) > 0.5, askedHeight != height else { return }
      askedHeight = height
      invalidateIntrinsicContentSize()
    }

    /// A chunk drawn again with more text asks for its height at once: its
    /// own next layout comes only when the row below is already placed.
    /// Whether it asked.
    func resizesForText() -> Bool {
      guard let chunk = body as? ChunkView, chunk.bounds.width > 0 else { return false }
      let asked = askedHeight
      chunkLaidOut(needing: chunk.height(for: chunk.bounds.width))
      return askedHeight != asked
    }

    /// What the cell says when it speaks for its message, worked out when
    /// VoiceOver asks.
    private var words: (() -> String)?
    private var actions: (() -> [UIAccessibilityCustomAction])?

    override var accessibilityLabel: String? {
      get { words?() ?? super.accessibilityLabel }
      set { super.accessibilityLabel = newValue }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get { actions?() ?? super.accessibilityCustomActions }
      set { super.accessibilityCustomActions = newValue }
    }

    /// The cell speaks for its whole message, as one element, its links as
    /// its actions. A chunk's code and formula boxes stay their own: their
    /// buttons are reachable.
    func speak(
      as words: @escaping () -> String, header: Bool,
      actions: @escaping () -> [UIAccessibilityCustomAction]
    ) {
      self.words = words
      self.actions = actions
      accessibilityTraits = header ? .header : .staticText
      hideWords()
      // A question of files alone: its files are controls, so the first one
      // says whose message it is and carries the message's actions.
      if let strip = body as? FileStrip {
        isAccessibilityElement = false
        strip.speak(words, actions: actions)
        return
      }
      // With a box inside, the cell is a container: the message's words
      // and actions go on its first text, and the boxes follow.
      isAccessibilityElement = !((body as? ChunkView)?.hasBoxes ?? false)
      (body as? ChunkView)?.speak(isAccessibilityElement ? nil : (words, actions, header))
    }

    /// Only the cell's controls speak: its words, if it has any, were said
    /// by its message's speaking item.
    func speakControlsOnly() {
      isAccessibilityElement = false
      words = nil
      actions = nil
      accessibilityLabel = nil
      accessibilityCustomActions = nil
      (body as? ChunkView)?.speak(nil)
      hideWords()
    }

    /// A message's words are said once, by its speaking item: here they are
    /// hidden. A chunk hides only its prose, so its boxes' buttons stay.
    private func hideWords() {
      guard let item, Self.hasWords(item.content) else {
        body?.accessibilityElementsHidden = false
        return
      }
      if let chunk = body as? ChunkView {
        chunk.accessibilityElementsHidden = false
        chunk.hideProse()
      } else {
        body?.accessibilityElementsHidden = true
      }
    }

    /// Items that hold a message's words rather than controls: one of them
    /// speaks for the whole message.
    static func hasWords(_ content: TranscriptItem.Content) -> Bool {
      switch content {
      case .chunk, .header, .question, .held, .thinking: true
      default: false
      }
    }

    func release() {
      (body as? ChunkView)?.release()
      released = true
    }

    private func install(_ view: UIView) {
      guard body !== view else { return }
      body?.removeFromSuperview()
      body = view
      view.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(view)
      let guide = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: guide.topAnchor),
        view.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
      ])
    }

    /// The line that says which earlier attachments an answer's request left
    /// out (the core's `kAttachmentsLeftOutAction`): a note, not a step.
    static func saysLeftOut(_ block: MessageBlockDto) -> Bool {
      block.kind == .status && block.statuses?.last?.action == "attachments_left_out"
    }

    static func symbol(_ block: MessageBlockDto) -> String {
      switch block.kind {
      case .status where saysLeftOut(block): "text.alignleft"
      case .reasoning: "brain"
      case .toolCalls: "wrench.and.screwdriver"
      case .codeInterpreter, .codeExecution: "chevron.left.forwardslash.chevron.right"
      case .status: "magnifyingglass"
      case .compaction: "rectangle.compress.vertical"
      default: "text.alignleft"
      }
    }

    static func label(_ style: UIFont.TextStyle, _ color: UIColor) -> UILabel {
      let label = UILabel()
      label.font = .preferredFont(forTextStyle: style)
      label.adjustsFontForContentSizeCategory = true
      label.textColor = color
      label.numberOfLines = 0
      return label
    }
  }

  // MARK: Question

  /// The user's words in a bubble on the trailing side, at most 85% of the
  /// width (all of it at the largest text sizes), with Edit, Copy and Delete
  /// on a long press where the core's rule offers each.
  private final class QuestionBubble: UIView, UIContextMenuInteractionDelegate {
    private let bubble = UIView()
    private let text = PageItemCell.label(.body, .label)
    private var actions: PageItemCell.Actions?
    private var strings: ConduitStrings?
    private var narrow: NSLayoutConstraint!

    override init(frame: CGRect) {
      super.init(frame: frame)
      bubble.backgroundColor = .secondarySystemBackground
      bubble.layer.cornerRadius = 20
      bubble.layer.cornerCurve = .continuous
      for view in [bubble, text] { view.translatesAutoresizingMaskIntoConstraints = false }
      addSubview(bubble)
      bubble.addSubview(text)
      narrow = bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.85)
      NSLayoutConstraint.activate([
        bubble.topAnchor.constraint(equalTo: topAnchor),
        bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
        bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
        bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
        narrow,
        text.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
        text.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),
        text.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 12),
        text.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
      ])
      bubble.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ words: String, rightToLeft: Bool, actions: PageItemCell.Actions, strings: ConduitStrings) {
      text.text = words
      self.actions = actions
      self.strings = strings
      narrow.isActive = !traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let actions, let strings else { return nil }
      return Self.menu(actions, strings: strings)
    }

    /// A question's long-press menu, as the core offers it; nil for none.
    static func menu(_ actions: PageItemCell.Actions, strings: ConduitStrings) -> UIContextMenuConfiguration? {
      let offered = actions.questionMenu()
      guard !offered.isEmpty else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
        UIMenu(
          children: offered.map { action in
            switch action {
            case .edit:
              UIAction(title: strings.edit, image: UIImage(systemName: "pencil")) { _ in actions.edit() }
            case .copy:
              UIAction(title: strings.copy, image: UIImage(systemName: "doc.on.doc")) { _ in actions.copy() }
            case .delete:
              UIAction(
                title: strings.delete, image: UIImage(systemName: "trash"), attributes: .destructive
              ) { _ in actions.delete() }
            }
          })
      }
    }
  }

  // MARK: Files

  /// Files in a row: an image the chat holds inline shows its picture; any
  /// other file is a chip with its name and a symbol of its kind. A tap
  /// opens it as `ChatFileWay` says: in Quick Look, in the standard page,
  /// or not at all (a file with nothing to load, as Flutter's card).
  private final class FileStrip: UIView, UIContextMenuInteractionDelegate {
    private let scroll = UIScrollView()
    private var names: [String] = []
    /// A question of files alone has no bubble: its menu is here.
    private var menu: (PageItemCell.Actions, ConduitStrings)?
    private let stack = UIStackView()
    private var trailing: NSLayoutConstraint!
    private var leading: NSLayoutConstraint!

    override init(frame: CGRect) {
      super.init(frame: frame)
      scroll.showsHorizontalScrollIndicator = false
      scroll.scrollsToTop = false
      stack.axis = .horizontal
      stack.spacing = 8
      for view in [scroll, stack] { view.translatesAutoresizingMaskIntoConstraints = false }
      addSubview(scroll)
      scroll.addSubview(stack)
      leading = stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor)
      NSLayoutConstraint.activate([
        scroll.topAnchor.constraint(equalTo: topAnchor),
        scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        leading,
        stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
        scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: stack.heightAnchor),
      ])
      trailing = stack.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor)
      addInteraction(UIContextMenuInteraction(delegate: self))
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let (actions, strings) = menu else { return nil }
      return QuestionBubble.menu(actions, strings: strings)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(
      _ files: [ChatFileDto], trailing alignTrailing: Bool, actions: PageItemCell.Actions, strings: ConduitStrings,
      menu: Bool = false
    ) {
      self.menu = menu ? (actions, strings) : nil
      stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
      names = files.map { $0.name.isEmpty ? strings.file : $0.name }
      // A question's files sit over its bubble, on the trailing side.
      if alignTrailing { stack.insertArrangedSubview(UIView(), at: 0) }
      trailing.isActive = alignTrailing
      for file in files {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .medium
        let data = file.image ? InlineImage.data(file.dataUrl) : nil
        if let data, let picture = InlineImage.thumbnail(data, side: 96) {
          configuration.background.image = picture
          configuration.background.imageContentMode = .scaleAspectFill
          let button = FileButton(configuration: configuration)
          button.accessibilityLabel = file.name
          button.addAction(UIAction { _ in actions.openFile(file) }, for: .primaryActionTriggered)
          button.widthAnchor.constraint(equalToConstant: 96).isActive = true
          button.heightAnchor.constraint(equalToConstant: 96).isActive = true
          button.clipsToBounds = true
          stack.addArrangedSubview(button)
        } else {
          let kind = ChatFileWay.kind(file)
          configuration.image = UIImage(systemName: Self.symbol(kind))
          configuration.imagePadding = 6
          configuration.title = file.name.isEmpty ? strings.file : file.name
          configuration.titleLineBreakMode = .byTruncatingMiddle
          configuration.showsActivityIndicator = actions.fileOpening(file)
          let button = FileButton(configuration: configuration)
          button.accessibilityValue = Self.words(kind, strings)
          switch ChatFileWay(file) {
          case .server, .terminal:
            button.accessibilityHint = strings.nativeChatPageOpensFile
            button.addAction(UIAction { _ in actions.openFile(file) }, for: .primaryActionTriggered)
          case .nameOnly:
            // Nothing to open: a label, whose touches reach the strip's menu.
            button.isUserInteractionEnabled = false
            button.accessibilityTraits = .staticText
          case .inline, .standardPage:
            button.accessibilityHint = strings.nativeChatPageOpensStandardPage
            button.addAction(UIAction { _ in actions.stepAside() }, for: .primaryActionTriggered)
          }
          button.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
          stack.addArrangedSubview(button)
        }
      }
    }

    private static func symbol(_ kind: ChatFileWay.Kind) -> String {
      switch kind {
      case .image: "photo"
      case .audio: "waveform"
      case .document: "doc.text"
      case .file: "doc"
      case .canvas: "scribble"
      case .artifact: "cube"
      case .chat: "bubble.left"
      case .collection: "folder"
      case .libraryItem: "square.stack"
      }
    }

    private static func words(_ kind: ChatFileWay.Kind, _ strings: ConduitStrings) -> String? {
      switch kind {
      case .image: strings.imageFileType
      case .audio: strings.audioFileType
      case .document: strings.document
      case .file: strings.file
      case .canvas, .artifact, .chat, .collection, .libraryItem: nil
      }
    }

    /// The message's `words` said before the first file's name, with the
    /// message's actions on it: both worked out when VoiceOver asks, as a
    /// question's own words are, so a change of the row is heard.
    func speak(_ words: @escaping () -> String, actions: @escaping () -> [UIAccessibilityCustomAction]) {
      guard let first = stack.arrangedSubviews.first(where: { $0 is FileButton }) as? FileButton,
        let name = names.first
      else { return }
      first.spoken = { [words] in
        let said = words()
        return said.isEmpty ? name : "\(said), \(name)"
      }
      first.spokenActions = actions
    }
  }

  /// A file of a question; the first of a question of files alone also
  /// says the question's words and carries its actions.
  private final class FileButton: UIButton {
    var spoken: (() -> String)?
    var spokenActions: (() -> [UIAccessibilityCustomAction])?

    override var accessibilityLabel: String? {
      get { spoken?() ?? super.accessibilityLabel }
      set { super.accessibilityLabel = newValue }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get { spokenActions?() ?? super.accessibilityCustomActions }
      set { super.accessibilityCustomActions = newValue }
    }
  }

  // MARK: Lines

  /// A one-line caption: the held question's note, the model's name.
  private final class CaptionLabel: UIStackView {
    private let symbol = UIImageView()
    private let text = PageItemCell.label(.footnote, .secondaryLabel)
    private let asideButton = UIButton(type: .system)
    private var actions: PageItemCell.Actions?

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .horizontal
      spacing = 6
      alignment = .firstBaseline
      symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
      symbol.tintColor = .secondaryLabel
      symbol.setContentHuggingPriority(.required, for: .horizontal)
      asideButton.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
      asideButton.titleLabel?.adjustsFontForContentSizeCategory = true
      asideButton.addAction(UIAction { [weak self] _ in self?.actions?.stepAside() }, for: .primaryActionTriggered)
      for view in [symbol, text, asideButton] { addArrangedSubview(view) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(symbol name: String?, text words: String, trailing: Bool) {
      symbol.image = name.flatMap { UIImage(systemName: $0) }
      symbol.isHidden = name == nil
      symbol.tintColor = .secondaryLabel
      text.text = words
      text.textColor = .secondaryLabel
      text.textAlignment = trailing ? .right : .natural
      asideButton.isHidden = true
      accessibilityTraits = []
    }

    func showError(_ words: String, aside: String?, actions: PageItemCell.Actions) {
      self.actions = actions
      symbol.image = UIImage(systemName: "exclamationmark.triangle")
      symbol.isHidden = false
      symbol.tintColor = .systemRed
      text.text = words
      text.textColor = .systemRed
      text.textAlignment = .natural
      asideButton.setTitle(aside, for: .normal)
      asideButton.isHidden = aside == nil
    }
  }

  /// A row that acts on a tap. A plain `UIControl` sends no
  /// `.primaryActionTriggered` (only buttons and the like do), and answers
  /// no VoiceOver activation by itself: both are wired here.
  class TapRow: UIControl {
    var tap: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      addAction(UIAction { [weak self] _ in self?.tap?() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func accessibilityActivate() -> Bool {
      guard isEnabled, let tap else { return false }
      tap()
      return true
    }

    /// Down and up show the tap.
    override var isHighlighted: Bool {
      didSet { alpha = isHighlighted ? 0.5 : 1 }
    }
  }

  /// T3 Code's 28 pt one-line row: reasoning, tools, status, code runs; a
  /// tap opens it in place. At the largest text sizes it wraps rather than
  /// cut its words short.
  private final class DisclosureLine: TapRow {
    /// The line's type and ink, which Thread's line reads too.
    static let textStyle: UIFont.TextStyle = .subheadline
    static let ink: UIColor = .secondaryLabel
    private let symbol = UIImageView()
    private let text = PageItemCell.label(DisclosureLine.textStyle, DisclosureLine.ink)
    private let chevron = UIImageView()
    /// Never cut to one line.
    private var whole = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      for view in [symbol, chevron] {
        view.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        view.tintColor = DisclosureLine.ink
        view.setContentHuggingPriority(.required, for: .horizontal)
      }
      text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      wrapForTextSize()
      let stack = UIStackView(arrangedSubviews: [symbol, text, chevron])
      stack.axis = .horizontal
      stack.spacing = 6
      stack.alignment = .center
      stack.isUserInteractionEnabled = false
      stack.translatesAutoresizingMaskIntoConstraints = false
      addSubview(stack)
      NSLayoutConstraint.activate([
        heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
        stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        stack.leadingAnchor.constraint(equalTo: leadingAnchor),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      ])
      isAccessibilityElement = true
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      wrapForTextSize()
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      wrapForTextSize()
    }

    private func wrapForTextSize() {
      let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      let lines = large || whole ? 0 : 1
      guard text.numberOfLines != lines else { return }
      text.numberOfLines = lines
      invalidateIntrinsicContentSize()
    }

    func show(
      title: String, symbol name: String, opens: Bool, open: Bool, pending: Bool, failed: Bool = false,
      whole: Bool = false, strings: ConduitStrings, tap: @escaping () -> Void
    ) {
      self.tap = tap
      self.whole = whole
      symbol.image = UIImage(systemName: name)
      symbol.tintColor = failed ? .systemRed : DisclosureLine.ink
      text.text = title
      text.textColor = failed ? .systemRed : DisclosureLine.ink
      wrapForTextSize()
      chevron.image = UIImage(systemName: open ? "chevron.down" : "chevron.forward")
      chevron.isHidden = !opens
      isEnabled = opens
      accessibilityLabel = title
      accessibilityTraits = opens ? .button : .staticText
      if opens {
        accessibilityValue = open ? strings.chatListSectionExpanded : strings.chatListSectionCollapsed
      } else {
        accessibilityValue = nil
      }
    }
  }

  /// An opened sub-agent report's Thread: its word and an arrow up and out,
  /// drawn as the reasoning line above it is (its type, ink and pressed
  /// look), on a full-height target.
  private final class ThreadLine: TapRow {
    private let text = PageItemCell.label(DisclosureLine.textStyle, DisclosureLine.ink)
    private let arrow = UIImageView(image: UIImage(systemName: "arrow.up.right"))

    override init(frame: CGRect) {
      super.init(frame: frame)
      arrow.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: DisclosureLine.textStyle)
      arrow.tintColor = DisclosureLine.ink
      let stack = UIStackView(arrangedSubviews: [text, arrow])
      stack.axis = .horizontal
      stack.spacing = 4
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
    }

    func show(_ word: String, tap: @escaping () -> Void) {
      self.tap = tap
      text.text = word
      accessibilityLabel = word
    }
  }

  /// Something the page does not draw, named, opening the standard page.
  private final class AsideLine: TapRow {
    private let text = PageItemCell.label(.subheadline, .secondaryLabel)
    private let symbol = UIImageView(image: UIImage(systemName: "arrow.up.forward.app"))

    override init(frame: CGRect) {
      super.init(frame: frame)
      symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
      symbol.tintColor = .tintColor
      symbol.setContentHuggingPriority(.required, for: .horizontal)
      let stack = UIStackView(arrangedSubviews: [text, symbol])
      stack.axis = .horizontal
      stack.spacing = 8
      stack.alignment = .center
      stack.isUserInteractionEnabled = false
      stack.isLayoutMarginsRelativeArrangement = true
      stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
      stack.translatesAutoresizingMaskIntoConstraints = false
      backgroundColor = .secondarySystemBackground
      layer.cornerRadius = 8
      layer.cornerCurve = .continuous
      addSubview(stack)
      NSLayoutConstraint.activate([
        heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        stack.topAnchor.constraint(equalTo: topAnchor),
        stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      ])
      isAccessibilityElement = true
      accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ name: String, strings: ConduitStrings, tap: @escaping () -> Void) {
      self.tap = tap
      text.text = "\(name) · \(strings.nativeChatPageStepAside)"
      accessibilityLabel = name
      accessibilityHint = strings.nativeChatPageOpensStandardPage
    }
  }

  // MARK: Under an answer

  /// The row under a finished answer: its actions by the core's rule, laid
  /// out by the person's Message Actions setting (`BarActions`), its
  /// sources, its versions, and More: the rest of the actions, Select Text,
  /// and the standard page for what this page does not do.
  private final class ActionBar: UIStackView {
    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .horizontal
      spacing = 0
      alignment = .center
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A small glyph in a 44-point target.
    private func icon(_ name: String, _ label: String, _ action: @escaping (UIButton) -> Void) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.image = UIImage(systemName: name)
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.baseForegroundColor = .secondaryLabel
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
      let button = UIButton(configuration: configuration)
      button.accessibilityLabel = label
      button.addAction(UIAction { [weak button] _ in if let button { action(button) } }, for: .primaryActionTriggered)
      button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      return button
    }

    /// What the bar shows, kept so it can lay out again at another width.
    private var shown:
      (
        pager: TranscriptRow.Pager?, sources: [ChatSourceDto], bar: BarActions, strings: ConduitStrings,
        actions: PageItemCell.Actions
      )?
    /// The width the bar last laid its controls out for.
    private var arrangedWidth: CGFloat = -1
    /// At most this many inline actions, after the row as laid out came out
    /// too narrow (`squeezed`); reset for another width or answer.
    private var inlineCap = Int.max
    /// The sources went into More after that as well: the actions are then
    /// fitted again into the room the capsule gave back.
    private var sourcesOut = false
    /// What the last arrangement kept inline, and each control in the row
    /// with the width it needs.
    private var kept = (inline: 0, sources: false)
    private var whole: [(view: UIView, needs: CGFloat)] = []

    func show(
      _ item: TranscriptItem.Content, row: TranscriptRow?, strings: ConduitStrings,
      actions: PageItemCell.Actions
    ) {
      guard case .bar(let pager, let sources, let bar) = item else {
        shown = nil
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        return
      }
      shown = (pager ?? row?.pager, sources, bar, strings, actions)
      inlineCap = .max
      sourcesOut = false
      arrange()
    }

    override func layoutSubviews() {
      if bounds.width != arrangedWidth {
        inlineCap = .max
        sourcesOut = false
        arrange()
      }
      super.layoutSubviews()
      // A measure can miss: when the row as laid out squeezes a control or
      // runs past the bar, it holds one action too many. Move one into More
      // and lay out again.
      while squeezed, kept.inline > 0 || kept.sources {
        if kept.inline > 0 {
          inlineCap = kept.inline - 1
        } else {
          sourcesOut = true
          inlineCap = .max
        }
        arrange()
        updateConstraintsIfNeeded()
        super.layoutSubviews()
      }
    }

    private var squeezed: Bool {
      whole.contains { $0.view.bounds.width + 0.5 < $0.needs || $0.view.frame.maxX > bounds.width + 0.5 }
    }

    /// Lays the controls out for the bar's width: the inline actions as far
    /// as they fit, the rest in More (`ActionFit`), so the bar holds at
    /// every width and text size, whatever the person put inline.
    private func arrange() {
      arrangedSubviews.forEach { $0.removeFromSuperview() }
      arrangedWidth = bounds.width
      whole = []
      guard let shown else { return }
      let (pager, sources, bar, strings, actions) = shown
      func width(_ view: UIView) -> Double {
        Double(view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width)
      }
      let inline = bar.inline.map { state in
        let look = ActionBarWords.look(state, strings: strings)
        let button = icon(look.symbol, look.title) { button in
          ActionBarWords.run(state, from: button, actions: actions)
          guard state.action == .copy else { return }
          button.configuration?.image = UIImage(systemName: "checkmark")
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            button.configuration?.image = UIImage(systemName: look.symbol)
          }
        }
        button.isEnabled = state.enabled
        return button
      }
      let sourceActions = sources.map { source in
        let url = source.url.flatMap(URL.init(string:))
        let action = UIAction(title: source.label, subtitle: url?.host) { _ in
          if let url { actions.openSource(url) }
        }
        if url == nil { action.attributes.insert(.disabled) }
        return action
      }
      var capsule: UIButton?
      if !sources.isEmpty {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.title = strings.nativeChatPageSources(count: sources.count)
        configuration.buttonSize = .mini
        // One line too, so it measures at its whole width.
        configuration.titleLineBreakMode = .byTruncatingTail
        let button = UIButton(configuration: configuration)
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: sourceActions)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        capsule = button
      }
      var paging: [UIView] = []
      var count: (label: UILabel, needs: CGFloat, view: Double)?
      if let pager {
        let previous = icon("chevron.backward", strings.previousLabel) { _ in actions.version(-1) }
        previous.isEnabled = pager.position > 0
        let next = icon("chevron.forward", strings.nextLabel) { _ in actions.version(1) }
        next.isEnabled = pager.position < pager.count - 1
        let label = PageItemCell.label(.footnote, .secondaryLabel)
        label.text = "\(pager.position + 1) / \(pager.count)"
        label.isAccessibilityElement = false
        // One line at its whole width: a label that may wrap measures at its
        // narrowest, so the fit left it too little room and it broke.
        label.numberOfLines = 1
        label.font = .preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        // Its width from its text, not from the view: a view measured out
        // of the window may report less than its text needs.
        let needs = ActionFit.lineWidth(label.text ?? "", attributes: [.font: label.font as Any])
        count = (label, needs, width(label))
        label.widthAnchor.constraint(greaterThanOrEqualToConstant: needs).isActive = true
        paging = [previous, label, next]
      }
      let more = icon("ellipsis", strings.more) { _ in }
      more.showsMenuAsPrimaryAction = true
      let measured = ActionFit.fit(
        inline: inline.map(width), sources: sourcesOut ? nil : capsule.map(width),
        fixed: paging.map(width).reduce(width(more), +),
        available: bounds.width > 0 ? Double(bounds.width) : .greatestFiniteMagnitude)
      let fit = ActionFit.Fit(inline: min(measured.inline, inlineCap), sourcesInline: measured.sourcesInline)
      kept = (fit.inline, capsule != nil && fit.sourcesInline)
      PageLog.log.debug(
        "action-bar width=\(Double(self.bounds.width)) count-text=\(Double(count?.needs ?? 0)) count-view=\(count?.view ?? 0) inline=\(fit.inline)/\(inline.count) fitted=\(measured.inline) cap=\(self.inlineCap)"
      )

      let moved = bar.inline.dropFirst(fit.inline) + bar.more
      let rest = moved.map { state in
        let look = ActionBarWords.look(state, strings: strings)
        let action = UIAction(title: look.title, image: UIImage(systemName: look.symbol)) { [weak more] _ in
          ActionBarWords.run(state, from: more, actions: actions)
        }
        if state.action == .delete { action.attributes.insert(.destructive) }
        if !state.enabled { action.attributes.insert(.disabled) }
        return action
      }
      var sections: [UIMenuElement] = [UIMenu(options: .displayInline, children: rest)]
      if capsule != nil, !fit.sourcesInline {
        sections.append(
          UIMenu(
            title: strings.nativeChatPageSources(count: sources.count), image: UIImage(systemName: "link"),
            children: sourceActions))
      }
      sections.append(
        UIMenu(
          options: .displayInline,
          children: [
            UIAction(title: strings.nativeChatPageSelectText, image: UIImage(systemName: "selection.pin.in.out")) {
              _ in actions.selectText()
            },
            UIAction(title: strings.nativeChatPageStepAside, image: UIImage(systemName: "arrow.up.forward.app")) {
              _ in actions.stepAside()
            },
          ]))
      more.menu = UIMenu(children: sections)

      for button in inline.prefix(fit.inline) { addArrangedSubview(button) }
      if let capsule, fit.sourcesInline { addArrangedSubview(capsule) }
      for view in paging { addArrangedSubview(view) }
      addArrangedSubview(more)
      addArrangedSubview(UIView())
      whole = arrangedSubviews.compactMap { view in
        if view === count?.label { return (view, count?.needs ?? 0) }
        if view === capsule { return (view, view.intrinsicContentSize.width) }
        return view is UIButton ? (view, max(44, view.intrinsicContentSize.width)) : nil
      }
    }
  }

  /// How an answer's action looks, what it is called, and what it does.
  enum ActionBarWords {
    static func look(_ state: AnswerActionState, strings: ConduitStrings) -> (symbol: String, title: String) {
      switch state.action {
      case .copy: ("doc.on.doc", strings.copy)
      case .tts: state.showsStop ? ("stop.fill", strings.ttsStop) : ("speaker.wave.2", strings.ttsListen)
      case .regenerate: ("arrow.clockwise", strings.regenerate)
      case .retry: ("arrow.clockwise", strings.retry)
      case .usage: ("info.circle", strings.usageInfo)
      case .share: ("square.and.arrow.up", strings.shareSystemSheet)
      case .delete: ("trash", strings.delete)
      case .merge: ("arrow.triangle.merge", strings.chatMergeResponsesAction)
      case .stopMerge: ("stop.circle", strings.chatMergeStopAction)
      case .retryWithoutEffort: ("slash.circle", strings.retryWithoutReasoningEffort)
      case .fork: ("arrow.triangle.branch", strings.chatBranchForkChat)
      case .hermesBranch: ("arrow.triangle.branch", strings.hermesBranchFromHere)
      case .hermesUndo: ("arrow.uturn.backward", strings.hermesUndoLastTurn)
      }
    }

    static func title(_ state: AnswerActionState, strings: ConduitStrings) -> String {
      look(state, strings: strings).title
    }

    /// Runs `state`'s action; `from` is the control it was picked from.
    static func run(_ state: AnswerActionState, from view: UIView? = nil, actions: PageItemCell.Actions) {
      switch state.action {
      case .copy: actions.copy()
      case .tts: state.showsStop ? actions.stopReadAloud() : actions.readAloud()
      case .regenerate, .retry: actions.regenerate()
      case .usage: actions.usage(view)
      case .share: actions.share(view)
      case .delete: actions.delete()
      case .merge: actions.merge()
      case .stopMerge: actions.stopMerge()
      case .retryWithoutEffort, .fork, .hermesBranch, .hermesUndo: actions.history(state.action)
      }
    }
  }

  /// The last answer's suggestions: each opens the standard page, where it
  /// is one tap from being sent (the native page sends nothing yet).
  private final class FollowUpList: UIStackView {
    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      alignment = .leading
      spacing = 2
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ suggestions: [String], tap: @escaping (String) -> Void) {
      arrangedSubviews.forEach { $0.removeFromSuperview() }
      for suggestion in suggestions {
        var configuration = UIButton.Configuration.plain()
        configuration.title = suggestion
        configuration.image = UIImage(systemName: "arrow.turn.down.right")
        configuration.imagePadding = 8
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
        configuration.titleAlignment = .leading
        configuration.titleLineBreakMode = .byWordWrapping
        let button = UIButton(configuration: configuration)
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.numberOfLines = 0
        button.addAction(UIAction { _ in tap(suggestion) }, for: .primaryActionTriggered)
        addArrangedSubview(button)
        // Wraps within the list at the largest text sizes, never past it.
        button.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor).isActive = true
      }
    }
  }
#endif
