#if os(iOS)
  import UIKit

  /// One chunk: its text segments drawn from layouts made once per width
  /// (`ChunkTextView`), its code and tables in boxes that scroll sideways.
  /// It places its pieces itself and knows its height for a width, so its
  /// cell is never sized by Auto Layout. A chunk of another shape reuses the
  /// views it has of each kind (`SegmentViews`) and makes only what it lacks.
  /// A long press on text puts a text view over that segment to select in.
  final class ChunkView: UIView, UITextViewDelegate {
    static let spacing: CGFloat = 8
    static let maxSpares = 6
    var context: ChunkContext?
    /// After each layout: the height its pieces need at the width it has.
    var onLaidOut: ((CGFloat) -> Void)?
    private(set) var pieces: [UIView] = []
    private var kinds: [Int] = []
    private var released = false
    /// Views a smaller chunk left over: empty, hidden.
    private var spares: [UIView] = []
    private var shown: (chunk: String, settled: Bool, renderer: ChunkRenderer, segments: [TranscriptMarkdown.Segment])?
    /// What was worked out for what is shown, by segment and width.
    private var layouts: [SegmentKey: ChunkTextLayout] = [:]
    private var boxHeights: [SegmentKey: CGFloat] = [:]
    private var selecting: (text: UITextView, piece: ChunkTextView, segment: NSAttributedString)?

    func show(
      _ segments: [TranscriptMarkdown.Segment], chunk: String, settled: Bool, renderer: ChunkRenderer
    ) {
      // A selection stays while its segment is shown unchanged: the answer
      // may be growing in a later one.
      let kept = selecting.flatMap { selecting in
        pieces.firstIndex { $0 === selecting.piece }.flatMap {
          ChunkSelection.stays(segment: $0, text: selecting.segment, in: segments) ? $0 : nil
        }
      }
      if kept == nil { endSelection() }
      let next = segments.map(Self.kind)
      if next != kinds { arrange(next) }
      if let kept, let selecting {
        if pieces.indices.contains(kept), pieces[kept] === selecting.piece {
          selecting.piece.isHidden = true
        } else {
          endSelection()
        }
      }
      released = false
      shown = (chunk, settled, renderer, segments)
      layouts = [:]
      boxHeights = [:]
      for (view, segment) in zip(pieces, segments) {
        switch segment {
        case .text:
          let piece = view as? ChunkTextView
          piece?.onLink = context.map { context in { _ = context.openLink($0) } }
          piece?.onSelect = { [weak self, weak piece] point in
            guard let self, let piece else { return }
            self.select(in: piece, at: point)
          }
        case .code(let language, let code):
          if let diagram = view as? DiagramView {
            // Drawn once settled: a diagram still arriving shows as its code.
            diagram.onLanded = { [weak self] in self?.setNeedsLayout() }
            diagram.show(
              code, strings: context?.strings, scenes: context?.diagrams, settled: settled,
              onAside: context?.stepAside)
            continue
          }
          guard let box = view as? CodeBox else { continue }
          guard let context else {
            box.show(title: language ?? "code", text: code)
            continue
          }
          box.show(
            title: language ?? context.strings.code, text: code, copy: context.strings.copy, aside: nil,
            onAside: context.stepAside)
        case .table(let rows):
          guard let box = view as? CodeBox else { continue }
          box.show(title: context == nil ? "table (grid not in M1)" : nil, text: Self.grid(rows))
        case .math(let formula):
          guard let piece = view as? FormulaView else { continue }
          // Drawn once settled: a formula still arriving shows as its source.
          piece.onLanded = { [weak self] in self?.setNeedsLayout() }
          piece.show(
            formula, strings: context?.strings, renderer: context?.formulas, settled: settled,
            onAside: context?.stepAside)
        }
      }
      if bounds.width > 0 { place() }
      setNeedsLayout()
    }

    /// The height its pieces take at `width`, spacing included.
    func height(for width: CGFloat) -> CGFloat {
      guard shown != nil, width > 0 else { return 0 }
      var total: CGFloat = 0
      for index in pieces.indices {
        total += pieceHeight(index, width) + (index > 0 ? Self.spacing : 0)
      }
      return ceil(total)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard bounds.width > 0, shown != nil, !released else { return }
      place()
      shown?.renderer.width = bounds.width
      onLaidOut?(height(for: bounds.width))
    }

    /// Lets go of what it drew; `show` draws it again.
    func release() {
      guard !released else { return }
      released = true
      endSelection()
      pieces.forEach(Self.empty)
      // The renderer keeps settled layouts it has room for; a cell waiting
      // for reuse keeps none, and none of a streaming chunk's.
      layouts = [:]
    }

    private func place() {
      let width = bounds.width
      var y: CGFloat = 0
      for (index, piece) in pieces.enumerated() {
        let height = pieceHeight(index, width)
        piece.frame = CGRect(x: 0, y: y, width: width, height: height)
        if let text = piece as? ChunkTextView { text.layout = textLayout(index, width) }
        y += height + Self.spacing
      }
      if let selecting { selecting.text.frame = selecting.piece.frame }
    }

    private func key(_ index: Int, _ width: CGFloat) -> SegmentKey? {
      shown.map { SegmentKey(chunk: $0.chunk, segment: index, width: Double(width), textSize: Self.textSize(traitCollection)) }
    }

    private func pieceHeight(_ index: Int, _ width: CGFloat) -> CGFloat {
      if pieces[index] is ChunkTextView { return textLayout(index, width)?.height ?? 0 }
      // Its picture's height, or its code box's: changes when the scene
      // lands, so never kept with the boxes'.
      if let diagram = pieces[index] as? DiagramView { return diagram.height(for: width) }
      // Its picture's height, or its source box's: changes when the picture
      // lands, so never kept with the boxes'.
      if let formula = pieces[index] as? FormulaView { return formula.height(for: width) }
      guard let shown, let key = key(index, width) else { return 0 }
      if let height = boxHeights[key] { return height }
      // A box measures itself once per content and width; its content is
      // the chunk's, and words of the language (`sizes` is cleared for one).
      let sizeKey = ChunkSizes.Key(text: "\(index) \(shown.chunk)", width: key.width, textSize: key.textSize)
      let height =
        (shown.settled ? shown.renderer.sizes.height(sizeKey).map { CGFloat($0) } : nil)
        ?? ceil(
          pieces[index].systemLayoutSizeFitting(
            CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
          ).height)
      if shown.settled { shown.renderer.sizes.store(Double(height), sizeKey) }
      boxHeights[key] = height
      return height
    }

    private func textLayout(_ index: Int, _ width: CGFloat) -> ChunkTextLayout? {
      guard let shown, shown.segments.indices.contains(index), case .text(let text) = shown.segments[index],
        let key = key(index, width)
      else { return nil }
      if let made = layouts[key] { return made }
      if shown.settled, let formulas = context?.formulas, Self.holdsInlineMath(text) {
        let made = mathLayout(text, key, formulas, shown.renderer)
        layouts[key] = made
        return made
      }
      let made = (shown.settled ? shown.renderer.layout(key) : nil) ?? ChunkTextLayout(text, width: width)
      if shown.settled { shown.renderer.store(made, key) }
      layouts[key] = made
      return made
    }

    // MARK: Maths inside a sentence

    /// A segment with maths in a sentence, its formulas drawn as pictures
    /// where they are made. Kept by the renderer under a key of its own once
    /// every picture is in (a layout made ahead holds the TeX as written);
    /// until then laid out again when a picture lands.
    private func mathLayout(
      _ text: NSAttributedString, _ key: SegmentKey, _ formulas: FormulaRenderer, _ renderer: ChunkRenderer
    ) -> ChunkTextLayout {
      let drawn = InlineMath.drawnKey(key, look: Self.look(traitCollection))
      if let kept = renderer.layout(drawn) { return kept }
      let resolved = InlineMathPictures.resolve(text, renderer: formulas, traits: traitCollection) { [weak self] in
        self?.layouts = [:]
        self?.setNeedsLayout()
      }
      let made = ChunkTextLayout(resolved.text, width: CGFloat(key.width))
      if resolved.complete { renderer.store(made, drawn) }
      return made
    }

    /// What a drawn formula's ink depends on besides the text size.
    private static func look(_ traits: UITraitCollection) -> String {
      "\(traits.userInterfaceStyle.rawValue) \(traits.accessibilityContrast.rawValue) \(traits.displayScale)"
    }

    /// A change of look or text size while it is on screen: its formulas
    /// are drawn again in the new one (the layouts it holds keep the old ink).
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard let previous, shown != nil,
        Self.look(previous) != Self.look(traitCollection) || Self.textSize(previous) != Self.textSize(traitCollection)
      else { return }
      layouts = [:]
      setNeedsLayout()
    }

    private static func holdsInlineMath(_ text: NSAttributedString) -> Bool {
      guard text.string.contains("$") else { return false }
      var found = false
      text.enumerateAttribute(InlineMath.key, in: NSRange(location: 0, length: text.length)) { value, _, stop in
        if value != nil {
          found = true
          stop.pointee = true
        }
      }
      return found
    }

    static func textSize(_ traits: UITraitCollection) -> String {
      "\(traits.preferredContentSizeCategory.rawValue) \(traits.legibilityWeight.rawValue)"
    }

    // MARK: Reuse

    /// The views for `next` in order; those left over are emptied, which
    /// stops what they wait for, and up to `maxSpares` are hidden and kept.
    private func arrange(_ next: [Int]) {
      let have = pieces + spares
      let plan = SegmentViews.plan(have: have.map(Self.kind(of:)), next: next)
      pieces = zip(next, plan.take).map { kind, index in index.map { have[$0] } ?? make(kind) }
      for piece in pieces {
        piece.isHidden = false
        if piece.superview !== self { addSubview(piece) }
      }
      let left = plan.left.map { have[$0] }
      for view in left {
        view.isHidden = true
        Self.empty(view)
      }
      spares = Array(left.prefix(Self.maxSpares))
      for view in left.dropFirst(Self.maxSpares) { view.removeFromSuperview() }
      kinds = next
    }

    private func make(_ kind: Int) -> UIView {
      switch kind {
      case 0: ChunkTextView()
      case 3: DiagramView()
      case 2: FormulaView()
      default: CodeBox()
      }
    }

    private static func kind(of view: UIView) -> Int {
      switch view {
      case is ChunkTextView: 0
      case is DiagramView: 3
      case is FormulaView: 2
      default: 1
      }
    }

    static func kind(_ segment: TranscriptMarkdown.Segment) -> Int {
      switch segment {
      case .text: 0
      case .code(let language, _) where language?.lowercased() == "mermaid": 3
      case .math: 2
      case .code, .table: 1
      }
    }

    private static func empty(_ view: UIView) {
      (view as? ChunkTextView)?.release()
      (view as? CodeBox)?.show(title: "", text: "")
      (view as? DiagramView)?.release()
      (view as? FormulaView)?.release()
    }

    // MARK: Selecting

    /// A text view over the segment, the word under the finger selected and
    /// the edit menu up; it goes once nothing is selected.
    private func select(in piece: ChunkTextView, at point: CGPoint) {
      endSelection()
      guard let layout = piece.layout else { return }
      let textView = Self.textView()
      textView.delegate = self
      textView.attributedText = layout.text
      textView.frame = piece.frame
      addSubview(textView)
      piece.isHidden = true
      // The segment as parsed, not as laid out: its formulas drawn as
      // pictures are object characters there, and it is what the next
      // `show` compares with.
      let source = pieces.firstIndex { $0 === piece }.flatMap { index -> NSAttributedString? in
        guard let shown, shown.segments.indices.contains(index), case .text(let text) = shown.segments[index] else {
          return nil
        }
        return text
      }
      selecting = (textView, piece, source ?? layout.text)
      textView.layoutIfNeeded()
      guard textView.becomeFirstResponder(), let position = textView.closestPosition(to: point) else { return }
      textView.selectedTextRange =
        textView.tokenizer.rangeEnclosingPosition(position, with: .word, inDirection: .storage(.forward))
        ?? textView.textRange(from: position, to: position)
      let menu = UIEditMenuInteraction(delegate: nil)
      textView.addInteraction(menu)
      menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
      guard textView === selecting?.text, textView.selectedRange.length == 0 else { return }
      // Not while the text view is telling of it.
      DispatchQueue.main.async { [weak self, weak textView] in
        guard let self, let textView, textView === self.selecting?.text, textView.selectedRange.length == 0
        else { return }
        self.endSelection()
      }
    }

    private func endSelection() {
      guard let selecting else { return }
      self.selecting = nil
      selecting.text.removeFromSuperview()
      if pieces.contains(where: { $0 === selecting.piece }) { selecting.piece.isHidden = false }
    }

    // MARK: VoiceOver

    /// Whether a code, table or formula box is among its pieces.
    var hasBoxes: Bool { pieces.contains { $0 is CodeBox || $0 is DiagramView || $0 is FormulaView } }

    /// Whether segment `index` shows as a picture (a drawn diagram or
    /// formula), which says its own words.
    func drawn(_ index: Int) -> Bool {
      guard pieces.indices.contains(index) else { return false }
      return (pieces[index] as? DiagramView)?.drawn ?? (pieces[index] as? FormulaView)?.drawn ?? false
    }

    /// Its prose is said by the message it belongs to: hidden from
    /// VoiceOver. Its boxes say only their buttons.
    func hideProse() {
      for view in pieces {
        if let box = view as? CodeBox {
          box.speaksBody = false
        } else if let diagram = view as? DiagramView {
          diagram.speaksBody = false
        } else if let formula = view as? FormulaView {
          formula.speaksBody = false
        } else {
          view.accessibilityElementsHidden = true
        }
      }
    }

    /// When the chunk speaks for its message but holds boxes, the message's
    /// words and actions sit on an element over its first text, before the
    /// boxes; nil takes it away.
    func speak(_ message: (words: () -> String, actions: () -> [UIAccessibilityCustomAction], header: Bool)?) {
      guard let message, let first = pieces.first else {
        accessibilityElements = nil
        return
      }
      let element = MessageElement(accessibilityContainer: self)
      element.words = message.words
      element.actions = message.actions
      element.accessibilityTraits = message.header ? .header : .staticText
      element.frameView = first
      var elements: [Any] = [element]
      for box in pieces where box is CodeBox || box is DiagramView || box is FormulaView { elements.append(box) }
      accessibilityElements = elements
    }

    /// Every text of the chunk, for VoiceOver and the whole-answer sheet.
    static func plainText(_ segments: [TranscriptMarkdown.Segment]) -> String {
      TranscriptMarkdown.plainText(segments)
    }

    // MARK: The selecting text view's links

    // A tapped link goes to the page, which opens only what the app's rule
    // allows; without a page nothing opens. iOS 17 asks for an action.
    @available(iOS 17.0, *)
    func textView(
      _ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction
    ) -> UIAction? {
      guard case .link(let url) = textItem.content else { return nil }
      return UIAction { [weak self] _ in _ = self?.context?.openLink(url) }
    }

    /// No long-press menu on a link: its Open would go round the app's rule.
    @available(iOS 17.0, *)
    func textView(
      _ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu
    ) -> UITextItem.MenuConfiguration? {
      guard case .link = textItem.content else { return .init(menu: defaultMenu) }
      return nil
    }

    func textView(
      _ textView: UITextView, shouldInteractWith url: URL, in range: NSRange,
      interaction: UITextItemInteraction
    ) -> Bool {
      if interaction == .invokeDefaultAction { _ = context?.openLink(url) }
      return false
    }

    static func textView() -> UITextView {
      let view = InlineMathPictures.SelectingTextView(usingTextLayoutManager: true)
      view.isEditable = false
      view.isScrollEnabled = false
      view.scrollsToTop = false
      view.backgroundColor = .clear
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.adjustsFontForContentSizeCategory = false
      // Links in the system's link colour, whatever tint the page sets for
      // its bar (T3 Code colours them; it does not underline them).
      view.linkTextAttributes = [.foregroundColor: UIColor.link]
      TextViewCensus.all.add(view)
      return view
    }

    static func grid(_ rows: [[String]]) -> String { TranscriptMarkdown.grid(rows) }
  }
#endif
