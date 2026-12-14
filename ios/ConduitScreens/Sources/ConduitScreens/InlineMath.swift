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

  /// `markdown` with each span a token, and the spans' TeX by token.
  static func lift(_ markdown: String) -> (text: String, tex: [String]) {
    guard markdown.contains("$") else { return (markdown, []) }
    var tex: [String] = []
    var lines: [String] = []
    var fence: (Character, Int)?
    for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      if let marker = trimmed.first, marker == "`" || marker == "~" {
        let run = trimmed.prefix { $0 == marker }.count
        if let (character, length) = fence {
          if marker == character, run >= length, trimmed.allSatisfy({ $0 == marker || $0 == " " }) { fence = nil }
          lines.append(String(line))
          continue
        }
        if run >= 3 {
          fence = (marker, run)
          lines.append(String(line))
          continue
        }
      }
      if fence != nil || TranscriptMarkdown.indentation(line) >= 4 {
        lines.append(String(line))
        continue
      }
      lines.append(liftLine(line, into: &tex))
    }
    return (lines.joined(separator: "\n"), tex)
  }

  private static func liftLine(_ line: Substring, into tex: inout [String]) -> String {
    var out = ""
    var index = line.startIndex
    var backslashes = 0
    while index < line.endIndex {
      let character = line[index]
      if character == "`" {
        // A code span runs to the next run of as many backticks.
        let run = line[index...].prefix { $0 == "`" }
        let after = line.index(index, offsetBy: run.count)
        if let end = line[after...].range(of: String(run)) {
          out += line[index..<end.upperBound]
          index = end.upperBound
        } else {
          out += run
          index = after
        }
        backslashes = 0
        continue
      }
      if character == "$", backslashes % 2 == 0, line[line.index(after: index)...].first == "$" {
        // `$$` in a line is not inline maths: kept as written.
        out += "$$"
        index = line.index(index, offsetBy: 2)
        backslashes = 0
        continue
      }
      if character == "$", backslashes % 2 == 0 {
        let start = line.index(after: index)
        if start < line.endIndex, line[start] != "$", let end = closing(line, from: start) {
          tex.append(String(line[start..<end]))
          out += "\(open)\(tex.count - 1)\(close)"
          index = line.index(after: end)
          backslashes = 0
          continue
        }
      }
      backslashes = character == "\\" ? backslashes + 1 : 0
      out.append(character)
      index = line.index(after: index)
    }
    return out
  }

  /// The next unescaped `$` after `start`, past at least one character.
  private static func closing(_ line: Substring, from start: Substring.Index) -> Substring.Index? {
    var index = start
    var backslashes = 0
    while index < line.endIndex {
      let character = line[index]
      if character == "$", backslashes % 2 == 0 { return index == start ? nil : index }
      backslashes = character == "\\" ? backslashes + 1 : 0
      index = line.index(after: index)
    }
    return nil
  }

  /// Each token put back as `$tex$`, in the token's attributes, marked with
  /// `key` holding its TeX.
  static func restore(_ text: NSAttributedString, _ tex: [String]) -> NSAttributedString {
    guard !tex.isEmpty, text.string.contains(open) else { return text }
    let result = NSMutableAttributedString(attributedString: text)
    for (range, index) in tokens(in: result.string).reversed() where tex.indices.contains(index) {
      var attributes = result.attributes(at: range.location, effectiveRange: nil)
      attributes[key] = tex[index]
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
