import Foundation

#if canImport(UIKit)
  import UIKit
  public typealias MarkdownFont = UIFont
  public typealias MarkdownColor = UIColor
#elseif canImport(AppKit)
  import AppKit
  public typealias MarkdownFont = NSFont
  public typealias MarkdownColor = NSColor
#endif

/// An answer's markdown as the measuring transcript draws it, read with
/// Foundation's parser (`AttributedString(markdown:)`, full syntax): text as
/// attributed strings for TextKit, and code and tables as their own pieces
/// that scroll sideways. The wire promises plain CommonMark, GFM and `$`
/// maths (`MessageBlockDto` text); maths is left as written.
public enum TranscriptMarkdown {
  /// One piece of a chunk, in order.
  public enum Segment: Equatable {
    case text(NSAttributedString)
    /// A fenced or indented code block: its language (the fence's first
    /// word) and its code, without the last newline.
    case code(language: String?, code: String)
    /// A table's cells, the header row first.
    case table([[String]])
    /// A display formula (a `$$` block), as written between its fences.
    case math(String)
  }

  public struct Style {
    public var body: MarkdownFont
    public var code: MarkdownFont
    public var text: MarkdownColor
    public var secondary: MarkdownColor
    /// Each heading level's font, 1 to 6; the last serves deeper ones.
    public var headings: [MarkdownFont]
    /// The gap after each paragraph inside a chunk.
    public var paragraphSpacing: CGFloat
    /// Whether the system's Bold Text is on. A text style's own font follows
    /// it, but a font derived from one does not: those name their weight.
    var boldText = false

    public init(
      body: MarkdownFont, code: MarkdownFont, text: MarkdownColor, secondary: MarkdownColor,
      headings: [MarkdownFont], paragraphSpacing: CGFloat = 8
    ) {
      self.body = body
      self.code = code
      self.text = text
      self.secondary = secondary
      self.headings = headings
      self.paragraphSpacing = paragraphSpacing
    }

    /// The system's text styles.
    public static var standard: Style {
      #if canImport(UIKit)
        let body = UIFont.preferredFont(forTextStyle: .body)
        let boldText = UIAccessibility.isBoldTextEnabled
        func bold(_ style: UIFont.TextStyle) -> UIFont {
          let font = UIFont.preferredFont(forTextStyle: style)
          if boldText { return font.weighted(BoldText.heading) }
          return UIFont(
            descriptor: font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor,
            size: 0)
        }
        var standard = Style(
          body: body,
          code: .monospacedSystemFont(ofSize: body.pointSize * 0.88, weight: BoldText.code),
          text: .label, secondary: .secondaryLabel,
          headings: [bold(.title1), bold(.title2), bold(.title3), bold(.headline)])
        standard.boldText = boldText
        return standard
      #else
        let size = NSFont.systemFontSize
        return Style(
          body: .systemFont(ofSize: size),
          code: .monospacedSystemFont(ofSize: size * 0.88, weight: .regular),
          text: .labelColor, secondary: .secondaryLabelColor,
          headings: [24, 20, 17, 15].map { NSFont.boldSystemFont(ofSize: $0) })
      #endif
    }
  }

  /// `markdown` in pieces. Never fails: what Foundation cannot read is shown
  /// as plain text.
  public static func segments(_ markdown: String, style: Style) -> [Segment] {
    let pieces = splitMath(markdown)
    guard pieces.count > 1 || pieces.first?.math == true else { return parse(markdown, style: style) }
    return pieces.flatMap { piece in
      piece.math ? [.math(piece.text)] : parse(piece.text, style: style)
    }
  }

  /// Every text of `segments`, as plain text: for VoiceOver and the
  /// whole-answer sheet.
  public static func plainText(_ segments: [Segment]) -> String {
    segments.map { segment in
      switch segment {
      case .text(let text): text.string
      case .code(_, let code): code
      case .table(let rows): grid(rows)
      case .math(let formula): formula
      }
    }.joined(separator: "\n\n")
  }

  /// A table's cells as a monospace grid.
  public static func grid(_ rows: [[String]]) -> String {
    let columns = rows.map(\.count).max() ?? 0
    let widths = (0..<columns).map { c in rows.map { c < $0.count ? $0[c].count : 0 }.max() ?? 0 }
    return rows.map { row in
      (0..<columns).map { c in
        let cell = c < row.count ? row[c] : ""
        return cell + String(repeating: " ", count: widths[c] - cell.count)
      }.joined(separator: "  ")
    }.joined(separator: "\n")
  }

  /// `markdown` cut around its display formulas: a line that starts with
  /// `$$` outside a code fence opens one, which runs to the line that ends
  /// with `$$` (the same line for a one-line formula). The wire writes maths
  /// only so (`MessageBlockDto`). An unclosed one is left as text.
  static func splitMath(_ markdown: String) -> [(math: Bool, text: String)] {
    guard markdown.contains("$$") else { return [(false, markdown)] }
    var pieces: [(math: Bool, text: String)] = []
    var prose: [Substring] = []
    /// An open formula's lines, and its fence's run of dollars: the
    /// producer makes it longer than any run inside (`_displayMath`).
    var formula: (lines: [Substring], dollars: Int)?
    // The port's fence rule (`StreamMarkdown.stableChunks`): a fence is its
    // character and run, and closes only on a line of at least that many of
    // that character and nothing else.
    var fence: (UInt8, Int)?
    let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
    func flushProse() {
      guard !prose.isEmpty else { return }
      let text = prose.joined(separator: "\n")
      if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pieces.append((false, text)) }
      prose = []
    }
    for line in lines {
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      if formula != nil {
        // In place: a copy would copy every line so far, each line.
        formula!.lines.append(line)
        let dollars = formula!.dollars
        if trimmed.trimmingCharacters(in: .whitespaces).hasSuffix(String(repeating: "$", count: dollars)) {
          flushProse()
          pieces.append((true, Self.formulaBody(formula!.lines.joined(separator: "\n"), dollars: dollars)))
          formula = nil
        }
        continue
      }
      let bytes = Array(line.utf8)
      let body = StreamMarkdown.trim(bytes, 0..<bytes.count)
      // A fence marker indented four columns is code, opening or closing
      // nothing (CommonMark).
      let marker = Self.indentation(line) < 4
      if let (c, run) = fence {
        let n = StreamMarkdown.leading(bytes, body, c)
        if marker && n >= run && n == body.count { fence = nil }
        prose.append(line)
        continue
      }
      if marker, let first = body.first.map({ bytes[$0] }), first == UInt8(ascii: "`") || first == UInt8(ascii: "~"),
        case let run = StreamMarkdown.leading(bytes, body, first), run >= 3
      {
        fence = (first, run)
        prose.append(line)
        continue
      }
      // Four columns of indentation make code, which is never a formula.
      if trimmed.hasPrefix("$$"), Self.indentation(line) < 4 {
        let dollars = trimmed.prefix { $0 == "$" }.count
        let fence = String(repeating: "$", count: dollars)
        let rest = trimmed.dropFirst(dollars).trimmingCharacters(in: .whitespaces)
        if rest.hasSuffix(fence) {
          flushProse()
          pieces.append((true, Self.formulaBody(String(trimmed), dollars: dollars)))
        } else {
          formula = ([line], dollars)
        }
        continue
      }
      prose.append(line)
    }
    // An unclosed formula stays text, as written.
    if let open = formula { prose += open.lines }
    flushProse()
    return pieces.isEmpty ? [(false, markdown)] : pieces
  }

  /// A formula's TeX without its fences of `dollars` dollars each.
  static func formulaBody(_ block: String, dollars: Int) -> String {
    let fence = String(repeating: "$", count: dollars)
    var text = block.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix(fence) { text.removeFirst(dollars) }
    if text.hasSuffix(fence) { text.removeLast(dollars) }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A line's indentation in columns, a tab to the next multiple of four.
  static func indentation(_ line: Substring) -> Int {
    var columns = 0
    for character in line {
      if character == " " {
        columns += 1
      } else if character == "\t" {
        columns += 4 - columns % 4
      } else {
        break
      }
    }
    return columns
  }

  static func parse(_ markdown: String, style: Style) -> [Segment] {
    // Maths inside a sentence is lifted out first: the parser would read its
    // `_` and `*` as emphasis.
    let (lifted, pieces) = InlineMath.lift(markdown)
    guard
      let parsed = try? AttributedString(
        markdown: lifted,
        options: .init(
          allowsExtendedAttributes: false, interpretedSyntax: .full,
          failurePolicy: .returnPartiallyParsedIfPossible))
    else {
      return [.text(NSAttributedString(string: markdown, attributes: plain(style)))]
    }
    var builder = Builder(style: style)
    for run in parsed.runs {
      builder.add(String(parsed[run.range].characters), run)
    }
    let segments = builder.finish()
    guard !pieces.isEmpty else { return segments }
    return segments.map { segment in
      switch segment {
      case .text(let text): .text(InlineMath.restore(text, pieces))
      case .table(let rows): .table(rows.map { $0.map { InlineMath.restore($0, pieces) } })
      case .code, .math: segment
      }
    }
  }

  static func plain(_ style: Style) -> [NSAttributedString.Key: Any] {
    [.font: style.body, .foregroundColor: style.text]
  }

  private struct Builder {
    let style: Style
    var segments: [Segment] = []
    var text = NSMutableAttributedString()
    /// The block the last text run was in (the innermost paragraph-level
    /// identity), to tell where a new block starts.
    var lastBlock: Int?
    var code: (identity: Int, language: String?, text: String)?
    var table: (identity: Int, rows: [[String]], row: Int?)?
    /// Each list's items seen so far, by the list's identity.
    var itemNumbers: [Int: Int] = [:]

    init(style: Style) { self.style = style }

    mutating func add(_ string: String, _ run: AttributedString.Runs.Run) {
      let components = run.presentationIntent?.components ?? []
      if let codeBlock = components.first(where: { if case .codeBlock = $0.kind { true } else { false } }) {
        guard case .codeBlock(let hint) = codeBlock.kind else { return }
        if code?.identity != codeBlock.identity {
          closeAll()
          let language = hint?.split(separator: " ").first.map(String.init)
          code = (codeBlock.identity, language, "")
        }
        code?.text += string
        return
      }
      if let tableIntent = components.first(where: { if case .table = $0.kind { true } else { false } }) {
        if table?.identity != tableIntent.identity {
          closeAll()
          table = (tableIntent.identity, [], nil)
        }
        let rowId = components.first { component in
          switch component.kind {
          case .tableRow, .tableHeaderRow: true
          default: false
          }
        }?.identity
        let column = components.lazy.compactMap { component -> Int? in
          if case .tableCell(let column) = component.kind { column } else { nil }
        }.first ?? 0
        if rowId != table?.row {
          table?.rows.append([])
          table?.row = rowId
        }
        guard var rows = table?.rows, !rows.isEmpty else { return }
        while rows[rows.count - 1].count <= column { rows[rows.count - 1].append("") }
        rows[rows.count - 1][column] += string
        table?.rows = rows
        return
      }
      if code != nil || table != nil { closeAll() }
      appendText(string, run, components)
    }

    private mutating func appendText(
      _ string: String, _ run: AttributedString.Runs.Run,
      _ components: [PresentationIntent.IntentType]
    ) {
      // The innermost block-level component that holds text directly.
      let block = components.first?.identity
      var attributes: [NSAttributedString.Key: Any] = plain(style)
      var depth = 0
      var quoted = false
      var heading: Int?
      for component in components {
        switch component.kind {
        case .header(let level): heading = level
        case .listItem: depth += 1
        case .blockQuote: quoted = true
        default: break
        }
      }
      if block != lastBlock {
        if text.length > 0 {
          text.append(NSAttributedString(string: "\n", attributes: attributes))
        }
        lastBlock = block
        if let marker = listMarker(components) {
          text.append(NSAttributedString(string: marker, attributes: attributes))
        }
        if components.contains(where: { $0.kind == .thematicBreak }) {
          text.append(NSAttributedString(string: "———", attributes: attributes))
        }
      }
      if let heading {
        attributes[.font] = style.headings[min(heading, style.headings.count) - 1]
      }
      if quoted { attributes[.foregroundColor] = style.secondary }
      let paragraph = NSMutableParagraphStyle()
      paragraph.paragraphSpacing = style.paragraphSpacing
      if depth > 0 || quoted {
        let indent = CGFloat(depth + (quoted ? 1 : 0)) * 18
        paragraph.firstLineHeadIndent = indent - (depth > 0 ? 14 : 0)
        paragraph.headIndent = indent
      }
      attributes[.paragraphStyle] = paragraph
      if let inline = run.inlinePresentationIntent {
        attributes[.font] = font(
          attributes[.font] as? MarkdownFont ?? style.body, inline, heading: heading != nil)
        if inline.contains(.strikethrough) {
          attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
      }
      if let link = run.link { attributes[.link] = link }
      var shown = string
      if run.imageURL != nil { shown = "[image: \(string)]" }
      text.append(NSAttributedString(string: shown, attributes: attributes))
    }

    /// The marker of a list item's first paragraph: a bullet, or its number.
    private mutating func listMarker(_ components: [PresentationIntent.IntentType]) -> String? {
      guard let itemIndex = components.firstIndex(where: { if case .listItem = $0.kind { true } else { false } }),
        case .listItem(let ordinal) = components[itemIndex].kind
      else { return nil }
      // Only the item's first block carries a marker.
      let item = components[itemIndex].identity
      guard itemNumbers[item] == nil else { return nil }
      itemNumbers[item] = ordinal
      let list = components.dropFirst(itemIndex + 1).first
      if case .orderedList? = list?.kind { return "\(ordinal). " }
      return "• "
    }

    private func font(
      _ base: MarkdownFont, _ inline: InlinePresentationIntent, heading: Bool
    ) -> MarkdownFont {
      if inline.contains(.code) { return style.code }
      #if canImport(UIKit)
        var traits = base.fontDescriptor.symbolicTraits
        if inline.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
        if inline.contains(.emphasized) { traits.insert(.traitItalic) }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        let font = UIFont(descriptor: descriptor, size: 0)
        guard style.boldText else { return font }
        if inline.contains(.stronglyEmphasized) { return font.weighted(BoldText.emphasis) }
        return font.weighted(heading ? BoldText.heading : BoldText.regular)
      #else
        var traits = base.fontDescriptor.symbolicTraits
        if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
        if inline.contains(.emphasized) { traits.insert(.italic) }
        return NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: 0) ?? base
      #endif
    }

    private mutating func closeAll() {
      if text.length > 0 {
        segments.append(.text(text))
        text = NSMutableAttributedString()
      }
      lastBlock = nil
      if let code {
        var body = code.text
        if body.hasSuffix("\n") { body.removeLast() }
        segments.append(.code(language: code.language, code: body))
        self.code = nil
      }
      if let table {
        segments.append(.table(table.rows))
        self.table = nil
      }
    }

    mutating func finish() -> [Segment] {
      closeAll()
      return segments
    }
  }
}

#if canImport(UIKit)
  /// The weights text takes under the system's Bold Text where its font does
  /// not follow the setting by itself: `regular` is the weight the system
  /// gives a text style, `heading` the one it gives its headline, and
  /// `emphasis` a step above, so that bold words stand out in a heading too.
  enum BoldText {
    static let regular = UIFont.Weight.semibold
    static let heading = UIFont.Weight.heavy
    static let emphasis = UIFont.Weight.black

    /// The weight for `monospacedSystemFont`, with the setting on or off.
    static var code: UIFont.Weight { UIAccessibility.isBoldTextEnabled ? regular : .regular }
  }

  extension UIFont {
    /// This text style's font in another weight; slant, design and size stay.
    /// The old traits are not merged in: a small bold italic then keeps its old
    /// weight. UIKit ignores the weight on a font from `monospacedSystemFont`:
    /// make that one in the weight instead.
    func weighted(_ weight: UIFont.Weight) -> UIFont {
      UIFont(
        descriptor: fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]]),
        size: 0)
    }
  }
#endif
