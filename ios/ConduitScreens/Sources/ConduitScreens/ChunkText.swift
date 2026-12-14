#if os(iOS)
  import UIKit

  /// One text segment laid out once for one width with TextKit 1, on any
  /// thread; after that only read (drawn and hit-tested) on the main thread.
  /// A `UITextView` under Auto Layout typesets its text again for its size
  /// and for its baselines each time its cell shows; this is once.
  final class ChunkTextLayout: @unchecked Sendable {
    let width: CGFloat
    let height: CGFloat
    /// The segment as given, links and all: what a selection shows.
    let text: NSAttributedString
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()
    private let container: NSTextContainer
    private let links: [(range: NSRange, url: URL)]

    init(_ text: NSAttributedString, width: CGFloat) {
      self.text = text
      self.width = width
      // Links in the system's link colour, as the text views had them; a
      // tap is matched here rather than by a link attribute.
      let shown = NSMutableAttributedString(attributedString: text)
      var links: [(NSRange, URL)] = []
      text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
        guard let url = value as? URL ?? (value as? String).flatMap(URL.init(string:)) else { return }
        links.append((range, url))
        shown.removeAttribute(.link, range: range)
        shown.addAttribute(.foregroundColor, value: UIColor.link, range: range)
      }
      self.links = links
      storage = NSTextStorage(attributedString: shown)
      container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
      container.lineFragmentPadding = 0
      manager.addTextContainer(container)
      storage.addLayoutManager(manager)
      manager.ensureLayout(for: container)
      height = ceil(manager.usedRect(for: container).height)
    }

    func draw(at origin: CGPoint) {
      let glyphs = manager.glyphRange(for: container)
      manager.drawBackground(forGlyphRange: glyphs, at: origin)
      manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }

    func link(at point: CGPoint) -> URL? {
      guard !links.isEmpty, storage.length > 0 else { return nil }
      var fraction: CGFloat = 0
      let glyph = manager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &fraction)
      let bounds = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
      guard bounds.insetBy(dx: -4, dy: -4).contains(point) else { return nil }
      let index = manager.characterIndexForGlyph(at: glyph)
      return links.first { NSLocationInRange(index, $0.range) }?.url
    }
  }

  /// Draws one text segment from its layout: no scroll view, no text
  /// interaction, no constraints. A tap on a link opens it; a long press asks
  /// the chunk for a text view to select in.
  final class ChunkTextView: UIView, UIGestureRecognizerDelegate {
    var layout: ChunkTextLayout? {
      didSet { if layout !== oldValue { setNeedsDisplay() } }
    }
    var onLink: ((URL) -> Void)?
    var onSelect: ((CGPoint) -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      isOpaque = false
      backgroundColor = .clear
      contentMode = .topLeft
      // The commit records the glyphs; the render server draws them.
      layer.drawsAsynchronously = true
      let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
      tap.delegate = self
      addGestureRecognizer(tap)
      let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
      press.delegate = self
      addGestureRecognizer(press)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) { layout?.draw(at: .zero) }

    /// Colours resolve as the text is drawn: drawn again in the new ones.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if traitCollection.hasDifferentColorAppearance(comparedTo: previous) { setNeedsDisplay() }
    }

    /// Lets go of what it drew.
    func release() {
      layout = nil
      layer.contents = nil
    }

    /// A tap is taken only on a link; any other is the list's.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let layout else { return false }
      if recognizer is UITapGestureRecognizer {
        return onLink != nil && layout.link(at: recognizer.location(in: self)) != nil
      }
      return onSelect != nil && layout.text.length > 0
    }

    /// The list's own tap (the composer lets go of the keyboard) still runs.
    func gestureRecognizer(
      _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { recognizer is UITapGestureRecognizer && other is UITapGestureRecognizer }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
      guard let url = layout?.link(at: recognizer.location(in: self)) else { return }
      onLink?(url)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
      guard recognizer.state == .began else { return }
      onSelect?(recognizer.location(in: self))
    }
  }
#endif
