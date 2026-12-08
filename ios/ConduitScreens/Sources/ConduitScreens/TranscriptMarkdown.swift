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
  }

  public struct Style {
    public var body: MarkdownFont
    public var code: MarkdownFont
    public var text: MarkdownColor
    public var secondary: MarkdownColor
    /// Each heading level's font, 1 to 6; the last serves deeper ones.
    public var headings: [MarkdownFont]

    public init(
      body: MarkdownFont, code: MarkdownFont, text: MarkdownColor, secondary: MarkdownColor,
      headings: [MarkdownFont]
    ) {
      self.body = body
      self.code = code
      self.text = text
      self.secondary = secondary
      self.headings = headings
    }

    /// The system's text styles.
    public static var standard: Style {
      #if canImport(UIKit)
        let body = UIFont.preferredFont(forTextStyle: .body)
        func bold(_ style: UIFont.TextStyle) -> UIFont {
          let font = UIFont.preferredFont(forTextStyle: style)
          return UIFont(
            descriptor: font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor,
            size: 0)
        }
        return Style(
          body: body,
          code: .monospacedSystemFont(ofSize: body.pointSize * 0.88, weight: .regular),
          text: .label, secondary: .secondaryLabel,
          headings: [bold(.title1), bold(.title2), bold(.title3), bold(.headline)])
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
    guard
      let parsed = try? AttributedString(
        markdown: markdown,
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
    return builder.finish()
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
      if depth > 0 || quoted {
        let paragraph = NSMutableParagraphStyle()
        let indent = CGFloat(depth + (quoted ? 1 : 0)) * 18
        paragraph.firstLineHeadIndent = indent - (depth > 0 ? 14 : 0)
        paragraph.headIndent = indent
        attributes[.paragraphStyle] = paragraph
      }
      if let inline = run.inlinePresentationIntent {
        attributes[.font] = font(attributes[.font] as? MarkdownFont ?? style.body, inline)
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

    private func font(_ base: MarkdownFont, _ inline: InlinePresentationIntent) -> MarkdownFont {
      if inline.contains(.code) { return style.code }
      #if canImport(UIKit)
        var traits = base.fontDescriptor.symbolicTraits
        if inline.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
        if inline.contains(.emphasized) { traits.insert(.traitItalic) }
        guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: 0)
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
