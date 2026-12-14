#if os(iOS)
  import UIKit

  /// Maths inside a sentence drawn as pictures: each span `InlineMath`
  /// marked becomes a picture on the text's baseline, from the page's
  /// formula renderer, at the size and colour of the words around it. A
  /// span whose picture is not made yet is asked for and stays as written;
  /// one that cannot be drawn stays as written for good.
  @MainActor
  enum InlineMathPictures {
    /// `text` with every span whose picture is known drawn as it, and
    /// whether none is still to come (the layout can then be kept).
    static func resolve(
      _ text: NSAttributedString, renderer: FormulaRenderer, traits: UITraitCollection,
      landed: @escaping () -> Void
    ) -> (text: NSAttributedString, complete: Bool) {
      var spans: [(NSRange, FormulaRenderer.Key, UIFont)] = []
      text.enumerateAttribute(InlineMath.key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
        guard let tex = (value as? InlineMath.Span)?.tex else { return }
        let attributes = text.attributes(at: range.location, effectiveRange: nil)
        let font = attributes[.font] as? UIFont ?? .preferredFont(forTextStyle: .body)
        let color = (attributes[.foregroundColor] as? UIColor ?? .label).resolvedColor(with: traits)
        guard let css = css(color) else { return }
        let scale = traits.displayScale > 0 ? traits.displayScale : 2
        spans.append(
          (range, FormulaRenderer.Key(tex: tex, size: Double(font.pointSize), scale: Double(scale), color: css, display: false), font))
      }
      guard !spans.isEmpty else { return (text, true) }
      let result = NSMutableAttributedString(attributedString: text)
      var complete = true
      for (range, key, font) in spans.reversed() {
        switch renderer.known(key) {
        case .picture(let picture)?:
          guard let image = UIImage(data: picture.png, scale: CGFloat(picture.scale)) else { continue }
          let attachment = NSTextAttachment(image: image)
          let size = image.size
          // On the baseline: the picture's ascent above it, the rest below.
          attachment.bounds = CGRect(x: 0, y: -(size.height - CGFloat(picture.ascent)), width: size.width, height: size.height)
          var attributes = result.attributes(at: range.location, effectiveRange: nil)
          attributes[.attachment] = attachment
          attributes[.font] = font
          result.replaceCharacters(
            in: range, with: NSAttributedString(string: "\u{FFFC}", attributes: attributes))
        case .failed?:
          continue
        case nil:
          complete = false
          Task {
            if case .picture = await renderer.render(key) { landed() }
          }
        }
      }
      return (result, complete)
    }

    /// The text view a selection is made in: Copy gives each drawn
    /// formula's source (`InlineMath.sourceText`), not its picture.
    final class SelectingTextView: UITextView {
      override func copy(_ sender: Any?) {
        let range = selectedRange
        guard range.length > 0, NSMaxRange(range) <= attributedText.length else { return super.copy(sender) }
        UIPasteboard.general.string = InlineMath.sourceText(attributedText.attributedSubstring(from: range))
      }
    }

    private static func css(_ color: UIColor) -> String? {
      var red: CGFloat = 0
      var green: CGFloat = 0
      var blue: CGFloat = 0
      var alpha: CGFloat = 0
      guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
      func channel(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
      return "rgba(\(channel(red)),\(channel(green)),\(channel(blue)),\(Double(channel(alpha)) / 255))"
    }
  }
#endif
