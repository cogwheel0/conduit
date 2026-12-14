import Foundation

/// Maths inside a sentence, as the wire writes it (`MessageBlockDto`): a
/// `$…$` span on one line, every prose dollar escaped (`\$`), never inside
/// code. Lifted out before the markdown parser, which would read a `_` or
/// `*` in it as emphasis, and put back as written, marked with `key`, so the
/// page can draw it as a formula.
enum InlineMath {
  static let key = NSAttributedString.Key("conduit.inlineMath")
  private static let open: Character = "\u{E000}"
  private static let close: Character = "\u{E001}"

  /// Where a segment's layout with its formulas drawn is kept: apart from
  /// the layout of its words alone, and apart for each look (light or dark,
  /// contrast, scale), since its pictures hold their ink.
  static func drawnKey(_ key: SegmentKey, look: String) -> SegmentKey {
    SegmentKey(chunk: key.chunk + "\u{0}maths \(look)", segment: key.segment, width: key.width, textSize: key.textSize)
  }

  /// `markdown` with each span a token, and the spans' TeX by token. Read
  /// a paragraph at a time, as the markdown parser reads it: a code span
  /// may run onto the next line, and is code there too.
  static func lift(_ markdown: String) -> (text: String, tex: [String]) {
    guard markdown.contains("$") else { return (markdown, []) }
    var tex: [String] = []
    var out: [String] = []
    var paragraph: [Substring] = []
    var fence: (Character, Int)?
    func flush() {
      guard !paragraph.isEmpty else { return }
      out.append(liftParagraph(paragraph.joined(separator: "\n")[...], into: &tex))
      paragraph = []
    }
    for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      if let marker = trimmed.first, marker == "`" || marker == "~" {
        let run = trimmed.prefix { $0 == marker }.count
        if let (character, length) = fence {
          if marker == character, run >= length, trimmed.allSatisfy({ $0 == marker || $0 == " " }) { fence = nil }
          out.append(String(line))
          continue
        }
        if run >= 3 {
          flush()
          fence = (marker, run)
          out.append(String(line))
          continue
        }
      }
      if fence != nil || trimmed.isEmpty || TranscriptMarkdown.indentation(line) >= 4 {
        flush()
        out.append(String(line))
        continue
      }
      paragraph.append(line)
    }
    flush()
    return (out.joined(separator: "\n"), tex)
  }

  private static func liftParagraph(_ text: Substring, into tex: inout [String]) -> String {
    var out = ""
    var index = text.startIndex
    var backslashes = 0
    func copy(to end: Substring.Index) {
      out += text[index..<end]
      index = end
      backslashes = 0
    }
    while index < text.endIndex {
      let character = text[index]
      let next = text.index(after: index)
      if character == "`" {
        // A code span runs to the next run of as many backticks, lines and
        // all.
        let run = text[index...].prefix { $0 == "`" }
        let after = text.index(index, offsetBy: run.count)
        copy(to: text[after...].range(of: String(run))?.upperBound ?? after)
        continue
      }
      if character == "<", let end = autolinkEnd(text, from: index) {
        copy(to: end)
        continue
      }
      if character == "]", next < text.endIndex, text[next] == "(", let end = destinationEnd(text, from: next) {
        copy(to: end)
        continue
      }
      if character == "$", backslashes % 2 == 0, next < text.endIndex, text[next] == "$" {
        // `$$` in a line is not inline maths: kept as written.
        copy(to: text.index(after: next))
        continue
      }
      if character == "$", backslashes % 2 == 0, next < text.endIndex, let end = closing(text, from: next) {
        tex.append(String(text[next..<end]))
        out += "\(open)\(tex.count - 1)\(close)"
        index = text.index(after: end)
        backslashes = 0
        continue
      }
      backslashes = character == "\\" ? backslashes + 1 : 0
      out.append(character)
      index = next
    }
    return out
  }

  /// Past an angle autolink at `start` (`<scheme:…>` or `<name@host>`):
  /// its address is the link's, never maths.
  private static func autolinkEnd(_ text: Substring, from start: Substring.Index) -> Substring.Index? {
    let body = text[text.index(after: start)...].prefix { $0 != ">" && $0 != "<" && !$0.isWhitespace }
    let end = body.endIndex
    guard end < text.endIndex, text[end] == ">", body.contains(":") || body.contains("@") else { return nil }
    return text.index(after: end)
  }

  /// Past an inline link's destination, `(` at `start` to its matching `)`
  /// on the same line.
  private static func destinationEnd(_ text: Substring, from start: Substring.Index) -> Substring.Index? {
    var depth = 0
    var index = start
    while index < text.endIndex {
      switch text[index] {
      case "(": depth += 1
      case ")":
        depth -= 1
        if depth == 0 { return text.index(after: index) }
      case "\n": return nil
      default: break
      }
      index = text.index(after: index)
    }
    return nil
  }

  /// The next unescaped `$` after `start`, past at least one character and
  /// on the same line.
  private static func closing(_ text: Substring, from start: Substring.Index) -> Substring.Index? {
    var index = start
    var backslashes = 0
    while index < text.endIndex {
      let character = text[index]
      if character == "\n" { return nil }
      if character == "$", backslashes % 2 == 0 { return index == start ? nil : index }
      backslashes = character == "\\" ? backslashes + 1 : 0
      index = text.index(after: index)
    }
    return nil
  }

  /// One span's mark: its TeX, and which span it is, so two of the same
  /// formula side by side stay two (attributes that compare equal merge).
  final class Span: NSObject {
    let tex: String
    let index: Int
    init(tex: String, index: Int) {
      self.tex = tex
      self.index = index
    }
  }

  /// Each token put back as `$tex$`, in the token's attributes, marked with
  /// `key` holding its TeX.
  static func restore(_ text: NSAttributedString, _ tex: [String]) -> NSAttributedString {
    guard !tex.isEmpty, text.string.contains(open) else { return text }
    let result = NSMutableAttributedString(attributedString: text)
    for (range, index) in tokens(in: result.string).reversed() where tex.indices.contains(index) {
      var attributes = result.attributes(at: range.location, effectiveRange: nil)
      attributes[key] = Span(tex: tex[index], index: index)
      result.replaceCharacters(in: range, with: NSAttributedString(string: "$\(tex[index])$", attributes: attributes))
    }
    return result
  }

  /// Each token in a plain string (a table's cell) put back as written.
  static func restore(_ string: String, _ tex: [String]) -> String {
    guard !tex.isEmpty, string.contains(open) else { return string }
    let result = NSMutableString(string: string)
    for (range, index) in tokens(in: string).reversed() where tex.indices.contains(index) {
      result.replaceCharacters(in: range, with: "$\(tex[index])$")
    }
    return result as String
  }

  private static func tokens(in string: String) -> [(NSRange, Int)] {
    let text = string as NSString
    var found: [(NSRange, Int)] = []
    var location = 0
    while location < text.length {
      let start = text.range(of: String(open), range: NSRange(location: location, length: text.length - location))
      guard start.location != NSNotFound else { break }
      let after = start.location + start.length
      let end = text.range(of: String(close), range: NSRange(location: after, length: text.length - after))
      guard end.location != NSNotFound, let index = Int(text.substring(with: NSRange(location: after, length: end.location - after)))
      else { break }
      found.append((NSRange(location: start.location, length: end.location + end.length - start.location), index))
      location = end.location + end.length
    }
    return found
  }
}
