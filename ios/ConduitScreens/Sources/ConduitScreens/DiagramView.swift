#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A Mermaid diagram in a chunk: the scene the core laid out, painted to a
  /// picture that fits the text's width (down to `minScale`, then scrolling
  /// sideways). Until the scene comes, and when the core refuses it, its
  /// code in a box as before; only a refused one offers the standard page.
  /// A scene known before shows at once at its own height, so a diagram
  /// scrolled back to does not move.
  final class DiagramView: UIView, UIContextMenuInteractionDelegate {
    static let padding: CGFloat = 8
    /// Below this a diagram's words are too small to read: it scrolls.
    static let minScale = DiagramPainter.minScale
    private let box = CodeBox()
    private let scroll = UIScrollView()
    private let picture = UIImageView()
    private var code = ""
    private var strings: ConduitStrings?
    private var shown: (scene: DiagramSceneDto, image: UIImage, scale: CGFloat)?
    private var asking: Task<Void, Never>?
    private var boxHeight: (width: CGFloat, height: CGFloat)?
    /// Whether the code shown for a scene too large here offers the
    /// standard page.
    private var codeOffers: Bool?
    /// What it was last shown with, to show it again in the other theme.
    private var shownWith: (scenes: DiagramScenes?, settled: Bool, onAside: (() -> Void)?)?
    /// The scene came, or was refused: the chunk lays out again.
    var onLanded: (() -> Void)?
    /// Whether its code box says its code (not inside an answer, whose words
    /// the message says). A drawn diagram always says its words.
    var speaksBody = true {
      didSet {
        box.speaksBody = speaksBody
        updateAccessibility()
      }
    }

    private static let images: NSCache<NSString, UIImage> = {
      let cache = NSCache<NSString, UIImage>()
      cache.totalCostLimit = 24 * 1024 * 1024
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

    /// A diagram in a part of the answer still arriving (`settled` false)
    /// is its code until that part settles: it was never asked for, so it
    /// is not refused and offers no standard page.
    func show(
      _ code: String, strings: ConduitStrings?, scenes: DiagramScenes?, settled: Bool, onAside: (() -> Void)?
    ) {
      // Another diagram in a reused view starts at its leading edge.
      if code != self.code { scroll.contentOffset = .zero }
      self.code = code
      self.strings = strings
      shownWith = (scenes, settled, onAside)
      asking?.cancel()
      asking = nil
      let key = DiagramScenes.Key(code: code, dark: traitCollection.userInterfaceStyle == .dark)
      guard settled, let scenes else {
        showCode(refused: false, onAside: onAside)
        return
      }
      let known = scenes.known(key)
      if case .scene(let scene)? = known {
        showScene(scene)
        return
      }
      showCode(refused: DiagramScenes.offersStandardPage(known, settled: settled), onAside: onAside)
      guard known != .refused else { return }
      asking = Task { [weak self] in
        let outcome = await scenes.scene(key)
        guard let self, !Task.isCancelled, self.code == key.code else { return }
        switch outcome {
        case .scene(let scene): self.showScene(scene)
        case .refused, .unanswered:
          self.showCode(refused: DiagramScenes.offersStandardPage(outcome, settled: settled), onAside: onAside)
        }
        self.onLanded?()
      }
    }

    /// Light and dark are two scenes (Mermaid's two themes): a change of
    /// look asks for the other, whenever UIKit tells this view of it.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.userInterfaceStyle != traitCollection.userInterfaceStyle, !code.isEmpty,
        let shownWith
      else { return }
      show(code, strings: strings, scenes: shownWith.scenes, settled: shownWith.settled, onAside: shownWith.onAside)
      onLanded?()
    }

    func release() {
      shownWith = nil
      asking?.cancel()
      asking = nil
      shown = nil
      picture.image = nil
      // A view reused for another diagram starts at its leading edge.
      scroll.contentOffset = .zero
      box.show(title: "", text: "")
    }

    /// Whether it shows its picture, not its code.
    var drawn: Bool { shown != nil && !scroll.isHidden }

    func height(for width: CGFloat) -> CGFloat {
      if let shown, case .picture(let scale, _) = fit(shown.scene, width: width) {
        return ceil(CGFloat(shown.scene.height) * scale + Self.padding * 2)
      }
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

    /// Picture or code for the scene at `width`: chosen each layout, since
    /// the width changes (rotation) and a scene too large at one width may
    /// fit at another. The core's scene is kept either way.
    private func fit(_ scene: DiagramSceneDto, width: CGFloat) -> DiagramPainter.Fit {
      let screen = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
      // The page is narrowest across the screen's shorter side, less the
      // margins it has now.
      let margins = max(0, (window?.bounds.width ?? width) - width)
      let screenSize = window?.screen.bounds.size ?? CGSize(width: width, height: width)
      let narrowest = min(width, min(screenSize.width, screenSize.height) - margins)
      return DiagramPainter.fit(
        scene: CGSize(width: scene.width, height: scene.height), width: width, narrowest: max(1, narrowest),
        screen: screen)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      box.frame = bounds
      scroll.frame = bounds
      guard let shown, bounds.width > 0 else { return }
      // Too large to draw at this width (model-made sizes): its code, the
      // scene kept for a width it fits. The standard page only when it fits
      // at no width the page can have here.
      let scale: CGFloat
      let density: CGFloat
      switch fit(shown.scene, width: bounds.width) {
      case .picture(let fitted, let raster):
        scale = fitted
        density = raster.density
        if !box.isHidden {
          box.isHidden = true
          scroll.isHidden = false
          onLanded?()
        }
      case .code(let offersStandardPage):
        if box.isHidden || codeOffers != offersStandardPage {
          codeOffers = offersStandardPage
          box.isHidden = false
          scroll.isHidden = true
          picture.image = nil
          box.show(
            title: strings?.nativeChatPageDiagram ?? "diagram", text: code, copy: strings?.copy,
            aside: offersStandardPage ? strings?.nativeChatPageStepAside : nil,
            onAside: offersStandardPage ? shownWith?.onAside : nil)
          boxHeight = nil
          onLanded?()
        }
        return
      }
      let image =
        shown.scale == scale && shown.image.scale == density
        ? shown.image : paint(shown.scene, scale: scale, density: density)
      if picture.image !== image { picture.image = image }
      self.shown?.image = image
      self.shown?.scale = scale
      let size = image.size
      scroll.contentSize = CGSize(width: max(size.width, bounds.width), height: bounds.height)
      picture.frame = CGRect(
        x: max(0, (bounds.width - size.width) / 2), y: Self.padding, width: size.width, height: size.height)
    }

    private func showScene(_ scene: DiagramSceneDto) {
      // Painted at its scale once laid out; until then at full size.
      shown = (scene, UIImage(), 0)
      box.isHidden = true
      scroll.isHidden = false
      updateAccessibility()
      setNeedsLayout()
    }

    /// At `density` pixels a point: the screen's, or fewer for a diagram
    /// too large to draw at the screen's (`DiagramPainter.raster`).
    private func paint(_ scene: DiagramSceneDto, scale: CGFloat, density: CGFloat) -> UIImage {
      let dark = traitCollection.userInterfaceStyle == .dark
      let name = "\(dark) \(scale) \(density) \(code)" as NSString
      if let image = Self.images.object(forKey: name) { return image }
      let size = CGSize(width: CGFloat(scene.width) * scale, height: CGFloat(scene.height) * scale)
      let format = UIGraphicsImageRendererFormat(for: traitCollection)
      format.scale = density
      // On the page's own background, with no panel of its own: Mermaid's
      // light theme paints white, its dark theme nothing.
      var plain = scene
      plain.background = nil
      let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        context.cgContext.scaleBy(x: scale, y: scale)
        DiagramPainter.paint(plain, in: context.cgContext)
      }
      let pixels = size.width * size.height * format.scale * format.scale * 4
      Self.images.setObject(image, forKey: name, cost: Int(pixels))
      return image
    }

    private func showCode(refused: Bool, onAside: (() -> Void)?) {
      shown = nil
      boxHeight = nil
      picture.image = nil
      scroll.isHidden = true
      box.isHidden = false
      box.show(
        title: strings?.nativeChatPageDiagram ?? "diagram", text: code, copy: strings?.copy,
        aside: refused ? strings?.nativeChatPageStepAside : nil, onAside: refused ? onAside : nil)
      setNeedsLayout()
    }

    private func updateAccessibility() {
      let name = strings?.nativeChatPageDiagram ?? "diagram"
      // A label drawn twice in a row (a sequence diagram's participant, at
      // its top and bottom) is said once.
      let words = shown.map { scene in
        scene.scene.ops.compactMap { $0.kind == .text ? $0.text : nil }
          .reduce(into: [String]()) { said, label in if said.last != label { said.append(label) } }
          .joined(separator: ", ")
      }
      // Always its words: the message speaks the answer's text, where a
      // diagram is its Mermaid code, never the labels it draws.
      scroll.accessibilityLabel = words?.isEmpty == false ? "\(name), \(words!)" : name
      scroll.accessibilityCustomActions = strings.map { strings in
        [UIAccessibilityCustomAction(name: strings.copy) { [weak self] _ in
          self?.copyCode()
          return true
        }]
      }
    }

    private func copyCode() { UIPasteboard.general.string = code }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard shown != nil, let strings else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        UIMenu(children: [
          UIAction(title: strings.copy, image: UIImage(systemName: "doc.on.doc")) { _ in self?.copyCode() }
        ])
      }
    }
  }
#endif
