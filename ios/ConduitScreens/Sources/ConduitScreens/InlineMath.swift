import Foundation

/// Maths inside a sentence, lifted out of the markdown before Foundation's
/// parser (which would read a `_` or `*` in it as emphasis) and put back as
/// written, marked with `key`, for the page to draw.
///
/// It reads only what the core's producer writes for a plain renderer
/// (`normalizeTextForPlainMarkdown` in `conduit_markdown`), and is that
/// writer's exact inverse; it never recognises maths a model wrote. The
/// producer's grammar:
///
/// - An inline formula is a run of n dollars, the TeX on one line, and a run
///   of n dollars, where n is one more than the longest `$` run in the TeX
///   (escaped or not). When the TeX starts or ends with `$`, one space pads
///   each side. So the TeX never holds n dollars together: its closer is
///   the first run of n after the opener, and a longer run there is the
///   closer and the next formula's opener.
/// - Every other `$` in prose is escaped (`\$`), and so is every `<`
///   (`&lt;`): an unescaped `$` outside code is a delimiter.
/// - Left alone (verbatim): fenced code (a fence indented at most three
///   spaces; a backtick fence's info string holds no backtick; it closes on
///   a run of its character at least as long, indented at most three
///   spaces, followed only by spaces), indented code, code spans (a maximal
///   backtick run not escaped, to the next maximal run of the same length),
///   and angle autolinks. A link's destination is not maths either: it is
///   the link's address.
/// - A display formula is a block on lines of its own, cut out before this
///   runs (`TranscriptMarkdown.splitMath`).
///
/// The test of this is the core's table, `inline_math.json`, which the core
/// checks the producer against too.
enum InlineMath {
  static let key = NSAttributedString.Key("conduit.inlineMath")

  /// Markdown with each formula a token, `open` and the formula's index and
  /// `close`, and the TeX each stands for. The two are private-use
  /// characters the markdown holds neither as written nor as an entity, so
  /// everything else in it, links' addresses too, stays as written, and
  /// each pair in the parsed text is a token.
  struct Lifted {
    var text: String
    var tex: [String] = []
    var open: Unicode.Scalar = "\u{E000}"
    var close: Unicode.Scalar = "\u{E001}"
  }

  /// The formulas `markdown` holds, their TeX in order, and the markdown
  /// with each one (delimiters and all) taken out: what the shared cases
  /// (`inline_math.json`) hold a host to.
  static func spans(_ markdown: String) -> (tex: [String], outside: String) {
    let lifted = lift(markdown)
    return (lifted.tex, restore(lifted.text, lifted) { _ in "" })
  }

  /// Where a segment's layout with its formulas drawn is kept: apart from
  /// the layout of its words alone, and apart for each look (light or dark,
  /// contrast, scale), since its pictures hold their ink.
  static func drawnKey(_ key: SegmentKey, look: String) -> SegmentKey {
    SegmentKey(chunk: key.chunk + "\u{0}maths \(look)", segment: key.segment, width: key.width, textSize: key.textSize)
  }

  /// `markdown` with its formulas lifted out, a paragraph at a time, as the
  /// markdown parser reads it.
  static func lift(_ markdown: String) -> Lifted {
    var lifted = Lifted(text: markdown)
    guard markdown.contains("$") else { return lifted }
    let held = privateUse(in: markdown)
    let unused = (0xE000...0xF8FF).lazy.filter { !held.contains($0) }.compactMap(Unicode.Scalar.init).prefix(2)
    guard let open = unused.first, let close = unused.dropFirst().first else { return lifted }
    (lifted.open, lifted.close) = (open, close)
    var out: [String] = []
    var paragraph: [Substring] = []
    var fence: (Character, Int)?
    func flush() {
      guard !paragraph.isEmpty else { return }
      out.append(liftParagraph(Array(paragraph.joined(separator: "\n")), into: &lifted))
      paragraph = []
    }
    for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
      if let opened = fence {
        if closes(line, opened) { fence = nil }
        out.append(String(line))
        continue
      }
      if let opened = opens(line) {
        flush()
        fence = opened
        out.append(String(line))
        continue
      }
      // Indented code starts only where no paragraph runs: indented, a
      // paragraph's line goes on.
      if line.allSatisfy({ $0 == " " || $0 == "\t" }) || (paragraph.isEmpty && TranscriptMarkdown.indentation(line) >= 4) {
        flush()
        out.append(String(line))
        continue
      }
      paragraph.append(line)
    }
    flush()
    lifted.text = out.joined(separator: "\n")
    return lifted
  }

  /// The private-use characters `markdown` holds, as written or as numeric
  /// entities (`&#xE000;`), which the parser decodes. No named entity is
  /// one. Read once, however many there are: the text is a model's.
  private static func privateUse(in markdown: String) -> Set<UInt32> {
    var held: Set<UInt32> = []
    func note(_ value: UInt32) {
      if (0xE000...0xF8FF).contains(value) { held.insert(value) }
    }
    var scalars = markdown.unicodeScalars.makeIterator()
    var next = scalars.next()
    while let scalar = next {
      next = scalars.next()
      note(scalar.value)
      guard scalar == "&", next == "#" else { continue }
      next = scalars.next()
      var radix: UInt32 = 10
      if next == "x" || next == "X" {
        radix = 16
        next = scalars.next()
      }
      var value: UInt32 = 0
      while let digit = next.flatMap({ Character($0).hexDigitValue }), digit < radix {
        value = min(value * radix + UInt32(digit), 0x110000)
        next = scalars.next()
      }
      note(value)
    }
    return held
  }

  /// A fence opening on `line`: its character and run.
  private static func opens(_ line: Substring) -> (Character, Int)? {
    let spaces = line.prefix { $0 == " " }.count
    guard spaces <= 3 else { return nil }
    let rest = line.dropFirst(spaces)
    guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
    let run = rest.prefix { $0 == marker }.count
    guard run >= 3 else { return nil }
    if marker == "`", rest.dropFirst(run).contains("`") { return nil }
    return (marker, run)
  }

  private static func closes(_ line: Substring, _ fence: (Character, Int)) -> Bool {
    let spaces = line.prefix { $0 == " " }.count
    guard spaces <= 3 else { return false }
    let rest = line.dropFirst(spaces)
    let run = rest.prefix { $0 == fence.0 }.count
    return run >= fence.1 && rest.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
  }

  private static func liftParagraph(_ text: [Character], into lifted: inout Lifted) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    let spanEnds = codeSpans(text)
    var index = 0
    func copy(to end: Int) {
      out += String(text[index..<end])
      index = end
    }
    while index < text.count {
      let character = text[index]
      if let end = spanEnds[index] {
        copy(to: end)
      } else if character == "`" {
        // A run that opens nothing (escaped, or no run of its length after
        // it) is text.
        var end = index
        while end < text.count, text[end] == "`" { end += 1 }
        copy(to: end)
      } else if character == "<", let end = autolinkEnd(text, from: index) {
        copy(to: end)
      } else if character == "]", index + 1 < text.count, text[index + 1] == "(",
        let end = destinationEnd(text, from: index + 1)
      {
        // The link's address: never maths.
        copy(to: end)
      } else if character == "$", !escaped(text, index), let (tex, end) = formula(text, from: index) {
        out.unicodeScalars.append(lifted.open)
        out += String(lifted.tex.count)
        out.unicodeScalars.append(lifted.close)
        lifted.tex.append(tex)
        index = end
      } else if character == "$" {
        var end = index
        while end < text.count, text[end] == "$" { end += 1 }
        copy(to: end)
      } else {
        copy(to: index + 1)
      }
    }
    return out
  }

  private static func escaped(_ text: [Character], _ index: Int) -> Bool {
    var count = 0
    var cursor = index - 1
    while cursor >= 0, text[cursor] == "\\" {
      count += 1
      cursor -= 1
    }
    return count % 2 == 1
  }

  /// Each code span's end, by where it starts: a maximal backtick run not
  /// escaped, closed by the next maximal run of the same length. Found in
  /// one pass over the runs.
  private static func codeSpans(_ text: [Character]) -> [Int: Int] {
    var runs: [(start: Int, length: Int)] = []
    var index = 0
    while index < text.count {
      guard text[index] == "`" else {
        index += 1
        continue
      }
      var end = index
      while end < text.count, text[end] == "`" { end += 1 }
      runs.append((index, end - index))
      index = end
    }
    var ends: [Int: Int] = [:]
    var waiting: [Int: [Int]] = [:]
    // From the last run back: the nearest later run of each length.
    var nextOfLength: [Int?] = Array(repeating: nil, count: runs.count)
    for position in runs.indices.reversed() {
      nextOfLength[position] = waiting[runs[position].length]?.last
      waiting[runs[position].length, default: []].append(position)
    }
    var position = 0
    while position < runs.count {
      let run = runs[position]
      if !escaped(text, run.start), let closer = nextOfLength[position] {
        ends[run.start] = runs[closer].start + runs[closer].length
        position = closer + 1
      } else {
        position += 1
      }
    }
    return ends
  }

  /// Past an angle autolink at `start`: `<scheme:…>` (a scheme of two or
  /// more characters) or `<name@host>`.
  private static func autolinkEnd(_ text: [Character], from start: Int) -> Int? {
    var index = start + 1
    while index < text.count, !text[index].isWhitespace, text[index] != ">", text[index] != "<" { index += 1 }
    guard index < text.count, text[index] == ">" else { return nil }
    let body = text[(start + 1)..<index]
    if let colon = body.firstIndex(of: ":") {
      let scheme = body[body.startIndex..<colon]
      guard scheme.count >= 2, let first = scheme.first, first.isASCII, first.isLetter,
        scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
      else { return nil }
      return index + 1
    }
    guard let at = body.firstIndex(of: "@"), at > body.startIndex, at < body.index(before: body.endIndex) else { return nil }
    return index + 1
  }

  /// Past an inline link's destination, `(` at `start` to its `)`: the
  /// producer's pattern (`_linkDestination`), an address without spaces
  /// whose parentheses balance one level deep and an optional title. It
  /// stops at the first character that cannot go on, so no scan runs past
  /// its line or crosses another's.
  private static func destinationEnd(_ text: [Character], from start: Int) -> Int? {
    var index = start + 1
    func skipBlanks() { while index < text.count, text[index] == " " || text[index] == "\t" { index += 1 } }
    skipBlanks()
    var nested = false
    while index < text.count {
      let character = text[index]
      if character == "\\" {
        guard index + 1 < text.count, text[index + 1] != "\n" else { return nil }
        index += 2
      } else if character == "(" {
        guard !nested else { return nil }
        nested = true
        index += 1
      } else if character == ")" {
        if nested {
          nested = false
          index += 1
        } else {
          return index + 1
        }
      } else if character.isWhitespace {
        break
      } else {
        index += 1
      }
    }
    guard !nested else { return nil }
    skipBlanks()
    if index < text.count, let quote = text[index].quoteCloser {
      index += 1
      while index < text.count, text[index] != quote {
        if text[index] == "\n" || (quote == ")" && text[index] == "(") { return nil }
        index += text[index] == "\\" ? 2 : 1
      }
      guard index < text.count else { return nil }
      index += 1
      skipBlanks()
    }
    guard index < text.count, text[index] == ")" else { return nil }
    return index + 1
  }

  /// A formula at `start`: its TeX and where it ends, by the producer's run
  /// rule, on one line; nil when what is there is not what it writes.
  private static func formula(_ text: [Character], from start: Int) -> (String, Int)? {
    var opener = start
    while opener < text.count, text[opener] == "$" { opener += 1 }
    let length = opener - start
    var index = opener
    var run = 0
    var longest = 0
    while index < text.count, text[index] != "\n" {
      if text[index] == "$" {
        run += 1
        if run == length {
          let closer = index - length + 1
          guard closer > opener, longest == length - 1 else { return nil }
          var tex = String(text[opener..<closer])
          // The padding the producer adds when the TeX starts or ends with
          // a dollar.
          if tex.count >= 3, tex.first == " ", tex.last == " " {
            let inner = tex.dropFirst().dropLast()
            if inner.first == "$" || inner.last == "$" { tex = String(inner) }
          }
          return (tex, index + 1)
        }
      } else {
        longest = max(longest, run)
        run = 0
      }
      index += 1
    }
    return nil
  }

  /// One span's mark: its TeX, and which span it is, so two of the same
  /// formula side by side stay two (attributes that compare equal merge).
  /// Equal by both, so the same segment parsed again compares equal.
  final class Span: NSObject {
    let tex: String
    let index: Int
    init(tex: String, index: Int) {
      self.tex = tex
      self.index = index
    }

    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? Span else { return false }
      return other.tex == tex && other.index == index
    }

    override var hash: Int { tex.hashValue ^ index }
  }

  /// Each token put back: a formula as `$tex$`, in the token's attributes,
  /// marked with `key`.
  static func restore(_ text: NSAttributedString, _ lifted: Lifted) -> NSAttributedString {
    let found = tokens(in: text.string, lifted)
    guard !found.isEmpty else { return text }
    let result = NSMutableAttributedString(attributedString: text)
    for (range, index) in found.reversed() {
      var attributes = result.attributes(at: range.location, effectiveRange: nil)
      let tex = lifted.tex[index]
      attributes[key] = Span(tex: tex, index: index)
      result.replaceCharacters(in: range, with: NSAttributedString(string: "$\(tex)$", attributes: attributes))
    }
    return result
  }

  /// Each token in a plain string (a table's cell) put back as written.
  static func restore(_ string: String, _ lifted: Lifted) -> String {
    restore(string, lifted) { "$\($0)$" }
  }

  private static func restore(_ string: String, _ lifted: Lifted, math: (String) -> String) -> String {
    let found = tokens(in: string, lifted)
    guard !found.isEmpty else { return string }
    let result = NSMutableString(string: string)
    for (range, index) in found.reversed() { result.replaceCharacters(in: range, with: math(lifted.tex[index])) }
    return result as String
  }

  /// The text a selection copies: a formula drawn as a picture is its
  /// source, `$tex$`, not the picture's object character.
  static func sourceText(_ text: NSAttributedString) -> String {
    let result = NSMutableString(string: text.string)
    var replacements: [(NSRange, String)] = []
    text.enumerateAttribute(key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
      guard let span = value as? Span, (text.string as NSString).substring(with: range) == "\u{FFFC}" else { return }
      replacements.append((range, "$\(span.tex)$"))
    }
    for (range, source) in replacements.reversed() { result.replaceCharacters(in: range, with: source) }
    return result as String
  }

  /// The tokens in parsed text, and the formula each stands for.
  private static func tokens(in string: String, _ lifted: Lifted) -> [(NSRange, Int)] {
    guard !lifted.tex.isEmpty else { return [] }
    let text = string as NSString
    let (open, close) = (unichar(lifted.open.value), unichar(lifted.close.value))
    var found: [(NSRange, Int)] = []
    var start: Int?
    for (location, unit) in string.utf16.enumerated() {
      if unit == open {
        start = location
      } else if unit == close, let opened = start {
        let index = Int(text.substring(with: NSRange(location: opened + 1, length: location - opened - 1)))
        if let index, lifted.tex.indices.contains(index) {
          found.append((NSRange(location: opened, length: location - opened + 1), index))
        }
        start = nil
      }
    }
    return found
  }
}

extension Character {
  /// The character that closes a link title opened by this one.
  fileprivate var quoteCloser: Character? {
    switch self {
    case "\"": "\""
    case "'": "'"
    case "(": ")"
    default: nil
    }
  }
}
