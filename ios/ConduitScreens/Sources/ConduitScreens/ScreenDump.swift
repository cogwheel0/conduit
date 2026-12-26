// Debug builds only: no App Store or TestFlight build compiles it.
#if DEBUG && os(iOS)
  import UIKit

  /// Writes what the key window shows, UIKit views and accessibility
  /// elements, as the screen dump `tool/screen_check.dart` judges (its
  /// header describes the shape).
  ///
  /// The path is the `ConduitScreenDump` default (the launch argument
  /// `-ConduitScreenDump <path>`, or `defaults write` on the app's domain);
  /// a relative one is under the app's temporary folder. Posting the Darwin
  /// notification `app.cogwheel.conduit.screen-dump` (`xcrun simctl spawn
  /// booted notifyutil -p …`) writes a dump there; nothing else is written.
  @MainActor
  public enum ScreenDump {
    public static let notification = "app.cogwheel.conduit.screen-dump"
    static let pathKey = "ConduitScreenDump"

    private static var installed = false
    /// The keyboard's frame in the window's space while it is up.
    private static var keyboard: CGRect?

    public static func install() {
      guard !installed else { return }
      installed = true
      let center = NotificationCenter.default
      center.addObserver(
        forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
      ) { note in
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        MainActor.assumeIsolated { keyboard = end }
      }
      center.addObserver(
        forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { keyboard = nil }
      }
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), nil,
        { _, _, _, _, _ in
          DispatchQueue.main.async { MainActor.assumeIsolated { ScreenDump.writeRequested() } }
        },
        notification as CFString, nil, .deliverImmediately)
    }

    static func writeRequested() {
      guard let raw = UserDefaults.standard.string(forKey: pathKey), !raw.isEmpty else {
        NSLog("ScreenDump: no path; launch with -\(pathKey) <path>")
        return
      }
      let url =
        raw.hasPrefix("/")
        ? URL(fileURLWithPath: raw)
        : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(raw)
      guard let window = keyWindow() else {
        NSLog("ScreenDump: no key window")
        return
      }
      do {
        let data = try JSONSerialization.data(
          withJSONObject: dump(window), options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        NSLog("ScreenDump: wrote \(url.path)")
      } catch {
        NSLog("ScreenDump: \(error)")
      }
    }

    static func keyWindow() -> UIWindow? {
      UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)
    }

    /// The dump of `window`, its nodes back to front.
    public static func dump(_ window: UIWindow) -> [String: Any] {
      var walk = Walk(window: window)
      // A presented sheet or page covers what is under it, and VoiceOver
      // stays inside it.
      var top = window.rootViewController
      while let next = top?.presentedViewController { top = next }
      if let container = top?.presentationController?.containerView,
        top !== window.rootViewController
      {
        walk.modal = container
      }
      walk.view(window, parent: nil, clip: nil, fixed: nil, exposedAbove: true)
      let insets = window.safeAreaInsets
      var out: [String: Any] = [
        "platform": "ios",
        "source": "uikit",
        "screen": ["w": window.bounds.width, "h": window.bounds.height],
        "safeArea": [
          "top": insets.top, "left": insets.left, "bottom": insets.bottom, "right": insets.right,
        ],
        "scheme": window.traitCollection.userInterfaceStyle == .dark ? "dark" : "light",
        "nodes": walk.nodes,
      ]
      if let keyboard, keyboard.height > 0 {
        out["keyboard"] = rect(window.convert(keyboard, from: nil))
      } else {
        out["keyboard"] = NSNull()
      }
      return out
    }

    @MainActor fileprivate struct Walk {
      let window: UIWindow
      var nodes: [[String: Any]] = []
      var next = 0
      /// The top presentation's container; its earlier siblings are covered.
      var modal: UIView?

      init(window: UIWindow) { self.window = window }

      /// Under the top presentation, which VoiceOver does not leave.
      func behindModal(_ v: UIView) -> Bool {
        guard let modal, v !== modal, let siblings = modal.superview?.subviews,
          let mine = siblings.firstIndex(of: v), let its = siblings.firstIndex(of: modal)
        else { return false }
        return mine < its
      }

      /// Under a panel with a fill of its own, laid over it or over a view
      /// it is in. Not drawn, yet VoiceOver still reaches it.
      func paintedOver(_ v: UIView) -> Bool {
        // What `v` draws outside itself may still show beside the panel.
        func holds(_ inner: UIView) -> Bool {
          inner.subviews.allSatisfy { sub in
            v.bounds.contains(sub.convert(sub.bounds, to: v)) && (sub.clipsToBounds || holds(sub))
          }
        }
        guard v.clipsToBounds || holds(v) else { return false }
        var inside: UIView? = v
        while let view = inside, let parent = view.superview,
          let at = parent.subviews.firstIndex(of: view)
        {
          let over = parent.subviews[(at + 1)...].contains { over in
            !over.isHidden && over.alpha > 0.99
              && (over.backgroundColor?.resolvedColor(with: over.traitCollection).cgColor.alpha
                ?? 0) > 0.99
              // Rounded corners, a mask or a turn leave part of what is
              // under showing.
              && over.layer.cornerRadius == 0 && over.layer.mask == nil
              && over.transform.isIdentity
              // In the panel's own space: under a turned parent the
              // window's is a box around each.
              && over.bounds.contains(v.convert(v.bounds, to: over))
          }
          if over { return true }
          inside = parent
        }
        return false
      }

      mutating func id() -> String {
        next += 1
        return String(next)
      }

      /// `clip`: what ancestors that clip leave, scrollers excepted, in the
      /// window's space. `fixed`: what those inside the nearest scroller
      /// leave: no scrolling brings the rest in. `exposedAbove`: no ancestor
      /// hides its elements.
      mutating func view(
        _ v: UIView, parent: String?, clip: CGRect?, fixed: CGRect?, exposedAbove: Bool
      ) {
        let me = id()
        let frame = v.convert(v.bounds, to: window)
        let traits = v.accessibilityTraits
        var node: [String: Any] = [
          "id": me, "frame": rect(frame), "kind": kind(of: v),
        ]
        if let parent { node["parent"] = parent }
        if let clip { node["clip"] = rect(clip) }
        // VoiceOver passes over a view it cannot see, and what is under it.
        let unseen = v.isHidden || v.alpha < 0.01 || behindModal(v)
        let invisible =
          unseen || paintedOver(v)
          || (clip.map { $0.isEmpty || $0.intersection(frame).isNull } ?? false)
        if invisible { node["hidden"] = true }
        if let picture = v as? UIImageView, picture.image != nil { node["paints"] = true }
        // A system bar places and hit-tests its own items.
        // So are its own controls, at the size it gives them.
        if v is UINavigationBar || v is UITabBar || v is UIToolbar || v is UISwitch
          || v is UIStepper || v is UISegmentedControl || v is UISlider || v is UIPageControl
        {
          node["system"] = true
        }
        if let control = v as? UIControl, control.isUserInteractionEnabled {
          node["enabled"] = control.isEnabled
          node["hit"] = hitSize(control, within: fixed)
        } else {
          if traits.contains(.notEnabled) { node["enabled"] = false }
          if let fixed, kind(of: v) == "control" { node["hit"] = size(met(frame, fixed)) }
        }
        let exposed = exposedAbove && !unseen && v.isAccessibilityElement
        var a11y: [String: Any] = ["exposed": exposed, "role": role(traits)]
        if let label = v.accessibilityLabel { a11y["label"] = label }
        node["a11y"] = a11y
        describeText(of: v, into: &node)
        describeFill(of: v, frame: frame, into: &node)
        nodes.append(node)

        var inner = clip
        var innerFixed = v is UIScrollView ? nil : fixed
        if v.clipsToBounds, !(v is UIScrollView), v !== window {
          inner = met(frame, inner)
          innerFixed = met(frame, innerFixed)
        }
        // UIKit keeps a hidden view's whole subtree from VoiceOver.
        let childrenExposed = exposedAbove && !unseen && !v.accessibilityElementsHidden
        for sub in v.subviews {
          view(sub, parent: me, clip: inner, fixed: innerFixed, exposedAbove: childrenExposed)
        }
        // Elements that are not views: SwiftUI's, and Flutter's semantics.
        if let elements = v.accessibilityElements {
          for case let element as NSObject in elements where !(element is UIView) {
            self.element(
              element, parent: me, fixed: innerFixed, exposedAbove: childrenExposed, depth: 0)
          }
        }
      }

      mutating func element(
        _ e: NSObject, parent: String, fixed: CGRect?, exposedAbove: Bool, depth: Int
      ) {
        guard depth < 64 else { return }
        let me = id()
        let frame = window.convert(e.accessibilityFrame, from: nil)
        let traits = e.accessibilityTraits
        var a11y: [String: Any] = [
          "exposed": exposedAbove && e.isAccessibilityElement, "role": role(traits),
        ]
        if let label = e.accessibilityLabel { a11y["label"] = label }
        var node: [String: Any] = [
          "id": me, "parent": parent, "frame": rect(frame), "a11y": a11y,
          "kind": isControl(traits)
            ? "control" : traits.contains(.staticText) ? "text" : "container",
        ]
        if traits.contains(.notEnabled) { node["enabled"] = false }
        if let fixed, isControl(traits) { node["hit"] = size(met(frame, fixed)) }
        if traits.contains(.staticText), let label = e.accessibilityLabel { node["text"] = label }
        nodes.append(node)
        for case let child as NSObject in e.accessibilityElements ?? [] where !(child is UIView) {
          element(
            child, parent: me, fixed: fixed,
            exposedAbove: exposedAbove && !e.accessibilityElementsHidden, depth: depth + 1)
        }
      }

      func kind(of v: UIView) -> String {
        if v is UINavigationBar || v is UITabBar || v is UIToolbar { return "bar" }
        // A control that takes no touches is an ornament: a cell's chevron.
        if v is UIControl, v.isUserInteractionEnabled { return "control" }
        if v.isAccessibilityElement, v.isUserInteractionEnabled, isControl(v.accessibilityTraits) { return "control" }
        if v is UIScrollView { return "scroll" }
        if v is UILabel { return "text" }
        return "container"
      }

      func isControl(_ traits: UIAccessibilityTraits) -> Bool {
        !traits.intersection([.button, .link, .adjustable, .searchField, .keyboardKey]).isEmpty
      }

      func role(_ traits: UIAccessibilityTraits) -> String {
        let named: [(UIAccessibilityTraits, String)] = [
          (.button, "button"), (.link, "link"), (.adjustable, "adjustable"),
          (.searchField, "searchField"), (.header, "header"), (.image, "image"),
          (.staticText, "staticText"), (.tabBar, "tabBar"),
        ]
        return named.filter { traits.contains($0.0) }.map(\.1).joined(separator: ",")
      }

      /// What `clip` leaves of `frame`. Disjoint ones meet in `CGRect.null`,
      /// whose infinite origin JSON cannot hold; an empty rect hides as well.
      func met(_ frame: CGRect, _ clip: CGRect?) -> CGRect {
        let met = clip.map { $0.intersection(frame) } ?? frame
        return met.isNull ? CGRect(origin: frame.origin, size: .zero) : met
      }

      func size(_ r: CGRect) -> [String: Any] { ["w": r.width, "h": r.height] }

      /// The area a tap lands in: the control's box widened by however far
      /// `point(inside:)` answers past it, up to 22 pt each side, less what
      /// `fixed`, in the window's space, cuts of it.
      func hitSize(_ v: UIView, within fixed: CGRect?) -> [String: Any] {
        let b = v.bounds
        func reach(_ step: (CGFloat) -> CGPoint) -> CGFloat {
          var past: CGFloat = 0
          while past < 22, v.point(inside: step(past + 1), with: nil) { past += 1 }
          return past
        }
        let left = reach { CGPoint(x: b.minX - $0, y: b.midY) }
        let right = reach { CGPoint(x: b.maxX + $0 - 0.01, y: b.midY) }
        let top = reach { CGPoint(x: b.midX, y: b.minY - $0) }
        let bottom = reach { CGPoint(x: b.midX, y: b.maxY + $0 - 0.01) }
        let whole = CGRect(
          x: b.minX - left, y: b.minY - top, width: b.width + left + right,
          height: b.height + top + bottom)
        return size(met(whole, fixed.map { v.convert($0, from: window) }))
      }

      func describeText(of v: UIView, into node: inout [String: Any]) {
        let traits = v.traitCollection
        if let label = v as? UILabel, let text = label.text, !text.isEmpty {
          node["text"] = text
          describeFont(label.font, into: &node)
          let ink = label.textColor.resolvedColor(with: traits)
          node["fg"] = hex(ink)
          node["tone"] = tone(ink, traits)
          node["textRect"] = rect(
            label.convert(
              label.textRect(forBounds: label.bounds, limitedToNumberOfLines: label.numberOfLines),
              to: window))
          node["truncated"] = truncated(label)
          node["bg"] = hex(backdrop(under: v))
        } else if let field = v as? UITextField {
          let empty = field.text?.isEmpty ?? true
          // A secure field draws dots: never its text.
          let shown =
            empty
            ? field.placeholder
            : field.isSecureTextEntry
              ? String(repeating: "•", count: field.text?.count ?? 0) : field.text
          guard let shown, !shown.isEmpty else { return }
          node["text"] = shown
          if let font = field.font { describeFont(font, into: &node) }
          if empty {
            node["tone"] = "placeholder"
          } else if let ink = field.textColor?.resolvedColor(with: traits) {
            node["fg"] = hex(ink)
          }
          node["bg"] = hex(backdrop(under: v))
        } else if let textView = v as? UITextView, !textView.text.isEmpty {
          node["text"] = textView.text
          if let font = textView.font { describeFont(font, into: &node) }
          if let ink = textView.textColor?.resolvedColor(with: traits) { node["fg"] = hex(ink) }
          node["bg"] = hex(backdrop(under: v))
        }
      }

      func describeFont(_ font: UIFont, into node: inout [String: Any]) {
        node["fontSize"] = font.pointSize
        let traits =
          font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        let w = (traits?[.weight] as? CGFloat) ?? 0
        let steps: [(CGFloat, Int)] = [
          (-0.7, 100), (-0.5, 200), (-0.2, 300), (0.1, 400), (0.26, 500), (0.35, 600),
          (0.48, 700), (0.59, 800),
        ]
        node["fontWeight"] = steps.first { w < $0.0 }?.1 ?? 900
      }

      /// Whether the label's own layout needs more room than it has.
      func truncated(_ label: UILabel) -> Bool {
        guard !label.adjustsFontSizeToFitWidth, label.bounds.width > 0 else { return false }
        let far = CGFloat.greatestFiniteMagnitude
        let size = label.bounds.size
        if label.numberOfLines == 1 {
          let whole = label.textRect(
            forBounds: CGRect(x: 0, y: 0, width: far, height: size.height),
            limitedToNumberOfLines: 1)
          return whole.width > size.width + 1
        }
        let tall = CGRect(x: 0, y: 0, width: size.width, height: far)
        let whole = label.textRect(forBounds: tall, limitedToNumberOfLines: 0)
        let drawn = label.textRect(forBounds: tall, limitedToNumberOfLines: label.numberOfLines)
        return whole.height > min(drawn.height, size.height) + 1
      }

      func tone(_ ink: UIColor, _ traits: UITraitCollection) -> String {
        let roles: [(UIColor, String)] = [
          (.secondaryLabel, "secondary"), (.tertiaryLabel, "tertiary"),
          (.quaternaryLabel, "tertiary"), (.placeholderText, "placeholder"),
        ]
        let drawn = hex(ink)
        return roles.first { hex($0.0.resolvedColor(with: traits)) == drawn }?.1 ?? "primary"
      }

      /// A box with its own fill: the fill, what lies behind it, and whether
      /// a border or shadow outlines it.
      func describeFill(of v: UIView, frame: CGRect, into node: inout [String: Any]) {
        guard !(v is UIControl), !(v is UILabel), v !== window,
          let fill = v.backgroundColor?.resolvedColor(with: v.traitCollection),
          fill.cgColor.alpha > 0.01, !v.subviews.isEmpty
        else { return }
        node["fill"] = hex(fill)
        node["backdrop"] = hex(backdrop(under: v, skippingSelf: true))
        let layer = v.layer
        let border = layer.borderWidth > 0 && (layer.borderColor?.alpha ?? 0) > 0.01
        let shadow = layer.shadowOpacity > 0.01 && layer.shadowColor != nil
        node["edge"] = border || shadow
      }

      /// The colour drawn under `v`'s middle: the fills of its ancestors and
      /// of the siblings behind it, from the nearest out, composited until
      /// opaque; past the window, the scheme's page.
      func backdrop(under v: UIView, skippingSelf: Bool = false) -> UIColor {
        let p = v.convert(CGPoint(x: v.bounds.midX, y: v.bounds.midY), to: window)
        // Premultiplied, the nearest first.
        typealias Paint = (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
        var layers: [Paint] = []
        var opaque = false
        func over(_ top: Paint, _ under: Paint) -> Paint {
          let rest = 1 - top.a
          return (
            top.r + under.r * rest, top.g + under.g * rest, top.b + under.b * rest,
            top.a + under.a * rest
          )
        }
        /// Whether `view`'s fill reaches `p`: not in a rounded corner.
        func paints(_ view: UIView) -> Bool {
          let r = view.layer.cornerRadius
          guard r > 0 else { return true }
          let q = view.convert(p, from: window), b = view.bounds
          let dx = max(b.minX + r - q.x, q.x - (b.maxX - r), 0)
          let dy = max(b.minY + r - q.y, q.y - (b.maxY - r), 0)
          return dx * dx + dy * dy <= r * r
        }
        func fill(_ view: UIView) -> Paint? {
          guard let c = view.backgroundColor?.resolvedColor(with: view.traitCollection),
            c.cgColor.alpha > 0.01, paints(view)
          else { return nil }
          var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
          c.getRed(&r, green: &g, blue: &b, alpha: &a)
          return (r * a, g * a, b * a, a)
        }
        func add(_ paint: Paint) {
          layers.append(paint)
          opaque = paint.a > 0.99
        }
        /// What `view` and all in it draw at `p`: its fill, its subviews
        /// over that, and its own opacity over the whole.
        func drawn(_ view: UIView) -> Paint? {
          guard !view.isHidden, view.alpha > 0.01,
            view.convert(view.bounds, to: window).contains(p)
          else { return nil }
          var all: Paint = fill(view) ?? (0, 0, 0, 0)
          for sub in view.subviews { if let top = drawn(sub) { all = over(top, all) } }
          let a = view.alpha
          return all.a > 0.01 ? (all.r * a, all.g * a, all.b * a, all.a * a) : nil
        }
        func take(_ view: UIView) {
          guard !view.isHidden, view.alpha > 0.01, let c = fill(view) else { return }
          let a = view.alpha
          add((c.r * a, c.g * a, c.b * a, c.a * a))
        }
        if !skippingSelf { take(v) }
        var child = v
        while !opaque, let parent = child.superview {
          let index = parent.subviews.firstIndex(of: child) ?? 0
          for sibling in parent.subviews[..<index].reversed() where !opaque {
            if let paint = drawn(sibling) { add(paint) }
          }
          if opaque { break }
          take(parent)
          child = parent
        }
        let dark = window.traitCollection.userInterfaceStyle == .dark
        var rgb: Paint = dark ? (0, 0, 0, 1) : (1, 1, 1, 1)
        for paint in layers.reversed() { rgb = over(paint, rgb) }
        return UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
      }
    }

    nonisolated static func rect(_ r: CGRect) -> [String: Any] {
      ["x": r.minX, "y": r.minY, "w": r.width, "h": r.height]
    }

    nonisolated static func hex(_ c: UIColor) -> String {
      var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
      c.getRed(&r, green: &g, blue: &b, alpha: &a)
      func byte(_ v: CGFloat) -> String {
        String(format: "%02X", Int((min(max(v, 0), 1) * 255).rounded()))
      }
      return "#" + byte(r) + byte(g) + byte(b) + byte(a)
    }
  }

  @MainActor extension ScreenDump.Walk {
    fileprivate func rect(_ r: CGRect) -> [String: Any] { ScreenDump.rect(r) }
    fileprivate func hex(_ c: UIColor) -> String { ScreenDump.hex(c) }
  }
#endif
