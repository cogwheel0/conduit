#if os(iOS)
  import ConduitStrings
  import UIKit

  /// A display formula in a chunk: its picture from the page's
  /// `FormulaRenderer`, centred and scrolling sideways when wider than the
  /// text. Until the picture comes, and when it cannot be drawn, its source
  /// in a box as before. Only a box that failed offers the standard page.
  /// A picture made before (by source, size, scale and colour) shows at
  /// once, with its own height, so a formula scrolled back to does not
  /// move.
  final class FormulaView: UIView, UIContextMenuInteractionDelegate {
    static let padding: CGFloat = 6
    private let box = CodeBox()
    private let scroll = UIScrollView()
    private let picture = UIImageView()
    private var tex = ""
    private var strings: ConduitStrings?
    private var shown: (key: FormulaRenderer.Key, image: UIImage)?
    private var asking: Task<Void, Never>?
    /// What it was last shown with and for, to show it again in a new look.
    private var shownWith:
      (key: FormulaRenderer.Key?, renderer: FormulaRenderer?, settled: Bool, onAside: (() -> Void)?)?
    /// The source box's height at a width, measured once per content.
    private var boxHeight: (width: CGFloat, height: CGFloat)?
    /// Whether its source box says its source (not inside an answer, whose
    /// words the message says). A drawn formula always says its source.
    var speaksBody = true {
      didSet { box.speaksBody = speaksBody }
    }
    /// The picture came: the chunk lays out again.
    var onLanded: (() -> Void)?

    /// Decoded pictures, by what they were made for.
    private static let images: NSCache<KeyBox, UIImage> = {
      let cache = NSCache<KeyBox, UIImage>()
      cache.totalCostLimit = 16 * 1024 * 1024
      return cache
    }()

    override init(frame: CGRect) {
      super.init(frame: frame)
      scroll.showsHorizontalScrollIndicator = false
      scroll.scrollsToTop = false
      scroll.addSubview(picture)
      scroll.isAccessibilityElement = true
      scroll.accessibilityTraits = .image
      addSubview(box)
      addSubview(scroll)
      scroll.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A formula in a part of the answer still arriving (`settled` false)
    /// is its source until that part settles: it was not asked for, so it
    /// has not failed and offers no standard page.
    func show(
      _ tex: String, strings: ConduitStrings?, renderer: FormulaRenderer?, settled: Bool, onAside: (() -> Void)?
    ) {
      self.tex = tex
      self.strings = strings
      asking?.cancel()
      asking = nil
      shownWith = (key(), renderer, settled, onAside)
      guard settled, let renderer, let key = key() else {
        showSource(failed: false, onAside: onAside)
        return
      }
      let known = renderer.known(key)
      if let image = Self.image(for: key, renderer: renderer) {
        showPicture(image, key)
        return
      }
      showSource(failed: FormulaRenderer.offersStandardPage(known, settled: settled), onAside: onAside)
      guard known != .failed else { return }
      asking = Task { [weak self] in
        let outcome = await renderer.render(key)
        guard let self, !Task.isCancelled, self.tex == key.tex else { return }
        switch outcome {
        case .picture:
          let drawn = renderer.shown(after: outcome, for: key)
          guard let image = Self.image(for: key, renderer: renderer, drawn: drawn) else { return }
          self.showPicture(image, key)
          self.onLanded?()
        case .failed:
          self.showSource(failed: FormulaRenderer.offersStandardPage(outcome, settled: settled), onAside: onAside)
          self.onLanded?()
        }
      }
    }

    /// Light and dark, and the text size, are in the picture: a change of
    /// either while it is on screen asks for the picture in the new look.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard let shownWith, let now = key() else { return }
      if let was = shownWith.key, now.sameLook(as: was) { return }
      show(tex, strings: strings, renderer: shownWith.renderer, settled: shownWith.settled, onAside: shownWith.onAside)
      onLanded?()
    }

    /// Lets go of what it shows and stops asking.
    func release() {
      shownWith = nil
      asking?.cancel()
      asking = nil
      shown = nil
      picture.image = nil
      box.show(title: "", text: "")
    }

    /// Whether it shows its picture, not its source.
    var drawn: Bool { shown != nil && !scroll.isHidden }

    func height(for width: CGFloat) -> CGFloat {
      if let shown { return ceil(shown.image.size.height + Self.padding * 2) }
      if let boxHeight, boxHeight.width == width { return boxHeight.height }
      box.frame.size.width = width
      let height = ceil(
        box.systemLayoutSizeFitting(
          CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
          verticalFittingPriority: .fittingSizeLevel
        ).height)
      boxHeight = (width, height)
      return height
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      box.frame = bounds
      scroll.frame = bounds
      guard let image = shown?.image else { return }
      let size = image.size
      scroll.contentSize = CGSize(width: max(size.width, bounds.width), height: bounds.height)
      picture.frame = CGRect(
        x: max(0, (bounds.width - size.width) / 2), y: Self.padding, width: size.width, height: size.height)
    }

    private func key() -> FormulaRenderer.Key? {
      let traits = traitCollection
      let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
      var red: CGFloat = 0
      var green: CGFloat = 0
      var blue: CGFloat = 0
      var alpha: CGFloat = 0
      guard UIColor.label.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
      else { return nil }
      func channel(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
      let color = "rgba(\(channel(red)),\(channel(green)),\(channel(blue)),\(Double(channel(alpha)) / 255))"
      let scale = traits.displayScale > 0 ? traits.displayScale : 2
      return FormulaRenderer.Key(tex: tex, size: Double(font.pointSize * 1.1), scale: Double(scale), color: color)
    }

    /// `key`'s picture: decoded before, or `drawn`, or the renderer's.
    private static func image(
      for key: FormulaRenderer.Key, renderer: FormulaRenderer, drawn: FormulaRenderer.Picture? = nil
    ) -> UIImage? {
      let boxed = KeyBox(key)
      if let image = images.object(forKey: boxed) { return image }
      let picture: FormulaRenderer.Picture?
      if let drawn {
        picture = drawn
      } else if case .picture(let known)? = renderer.known(key) {
        picture = known
      } else {
        picture = nil
      }
      guard let made = picture, let image = UIImage(data: made.png, scale: CGFloat(made.scale)) else { return nil }
      images.setObject(image, forKey: boxed, cost: FormulaRenderer.decodedCost(png: made.png))
      return image
    }

    private func showPicture(_ image: UIImage, _ key: FormulaRenderer.Key) {
      shown = (key, image)
      picture.image = image
      box.isHidden = true
      scroll.isHidden = false
      updateAccessibility()
      setNeedsLayout()
    }

    private func showSource(failed: Bool, onAside: (() -> Void)?) {
      shown = nil
      boxHeight = nil
      picture.image = nil
      scroll.isHidden = true
      box.isHidden = false
      box.show(
        title: strings?.nativeChatPageFormula ?? "formula", text: tex, copy: strings?.copy,
        aside: failed ? strings?.nativeChatPageStepAside : nil, onAside: failed ? onAside : nil)
      setNeedsLayout()
    }

    private func updateAccessibility() {
      let name = strings?.nativeChatPageFormula ?? "formula"
      // Shown only when drawn, and then the message says only its name.
      scroll.accessibilityLabel = TranscriptWords.elementLabel(name: name, formula: tex)
      scroll.accessibilityCustomActions = strings.map { strings in
        [UIAccessibilityCustomAction(name: strings.copy) { [weak self] _ in
          self?.copyTex()
          return true
        }]
      }
    }

    private func copyTex() { UIPasteboard.general.string = tex }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard shown != nil, let strings else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        UIMenu(children: [
          UIAction(title: strings.copy, image: UIImage(systemName: "doc.on.doc")) { _ in self?.copyTex() }
        ])
      }
    }

    /// `NSCache` keys must be objects.
    private final class KeyBox: NSObject {
      let key: FormulaRenderer.Key
      init(_ key: FormulaRenderer.Key) { self.key = key }
      override var hash: Int { key.hashValue }
      override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }
  }
#endif
