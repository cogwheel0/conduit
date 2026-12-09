// A port of the Mac's `stable_chunks` and `streaming_cut`
// (desktop/crates/app/src/views/chat/markdown.rs). Offsets are UTF-8 bytes,
// as Rust's are, so the shared vectors (ios/ConduitScreens/Tests/Fixtures/
// stream_markdown.json, written by those functions) hold for both.

/// Where a streaming answer's markdown may be cut and split.
public enum StreamMarkdown {
  /// Text shorter than this is drawn as one piece.
  public static let chunkMin = 1_000

  /// The byte lengths of `markdown` split into pieces that each render on
  /// their own, at blank lines that end a paragraph-level block: never
  /// inside a code fence or display maths, never between list items or
  /// table rows, and never before an indented line. Every piece is at least
  /// `chunkMin` long (but the last). While an answer streams only the last
  /// piece changes.
  ///
  /// `shortcut: false` splits a short text too, as the rest of a longer one
  /// is split: for the rest after a split kept earlier.
  public static func stableChunks(_ markdown: [UInt8], shortcut: Bool = true) -> [Int] {
    let total = markdown.count
    if shortcut && total < chunkMin * 2 { return [total] }
    var chunks: [Int] = []
    var start = 0
    var fence: (UInt8, Int)?
    var math = false
    // Whether the last line with something on it is a list item or a table
    // row, found once per line rather than again for every blank line after
    // it (the same splits).
    var previousIsListOrTable = false
    // The next line with something on it is the same for every blank line
    // before it: classified once (the same splits).
    var nextClassified: (line: Int, isListOrTable: Bool)?
    var offset = 0
    var lines: [Range<Int>] = []
    var lineStart = 0
    for (i, byte) in markdown.enumerated() where byte == newline {
      lines.append(lineStart..<(i + 1))
      lineStart = i + 1
    }
    if lineStart < total { lines.append(lineStart..<total) }
    // The first line with something on it at or after each line, found once
    // rather than searched again from every blank line (the same splits).
    var nextContent = Array(repeating: lines.count, count: lines.count + 1)
    for j in lines.indices.reversed() {
      nextContent[j] = trim(markdown, lines[j]).isEmpty ? nextContent[j + 1] : j
    }
    for (i, line) in lines.enumerated() {
      let trimmed = trim(markdown, line)
      if let (c, run) = fence {
        let n = leading(markdown, trimmed, c)
        if n >= run && n == trimmed.count { fence = nil }
      } else if let first = trimmed.first.map({ markdown[$0] }), first == backtick || first == tilde {
        let run = leading(markdown, trimmed, first)
        if run >= 3 { fence = (first, run) }
      } else if starts(markdown, trimmed, dollars) {
        // `$$x$$` on one line opens and closes.
        if !contains(markdown, (trimmed.lowerBound + 2)..<trimmed.upperBound, dollars) {
          math.toggle()
        }
      }
      offset += line.count
      let blank = trimmed.isEmpty
      if blank, fence == nil, !math, offset - start >= chunkMin,
        !previousIsListOrTable,
        nextContent[i + 1] < lines.count, case let next = lines[nextContent[i + 1]],
        markdown[next.lowerBound] != space, markdown[next.lowerBound] != tab,
        !{
          if nextClassified?.line != nextContent[i + 1] {
            nextClassified = (nextContent[i + 1], isListOrTable(markdown, next))
          }
          return nextClassified!.isListOrTable
        }()
      {
        chunks.append(offset - start)
        start = offset
      }
      if !blank { previousIsListOrTable = isListOrTable(markdown, line) }
    }
    chunks.append(total - start)
    return chunks
  }

  /// Where the last stable chunk of `markdown` starts.
  static func lastChunkStart(_ markdown: [UInt8]) -> Int {
    markdown.count - (stableChunks(markdown).last ?? 0)
  }

  private static func isListOrTable(_ b: [UInt8], _ line: Range<Int>) -> Bool {
    var t = line.lowerBound
    while t < line.upperBound, isWhitespaceStart(b, t) { t = scalarEnd(b, t) }
    let rest = t..<line.upperBound
    if starts(b, rest, [pipe]) || starts(b, rest, [dash, space]) || starts(b, rest, [star, space])
      || starts(b, rest, [plus, space])
    {
      return true
    }
    var d = t
    while d < line.upperBound, isDigit(b[d]) { d += 1 }
    return d > t && (starts(b, d..<line.upperBound, [dot, space]) || starts(b, d..<line.upperBound, [close, space]))
  }

  // MARK: Streaming hold-back

  /// Longest stretch an open span is held back before it is shown as it is
  /// (a literal `$`, `*` or `[` that never closes must not stall the answer).
  static let holdDisplayMath = 4_000
  static let holdInline = 300
  /// An escaped `\$` that may open maths: inline spans are short, and a
  /// prose dollar must not hold the line for long.
  static let holdEscapedMath = 160
  static let holdStrong = 200
  static let holdEmphasis = 80
  static let holdLink = 600

  /// How much of a streaming answer's markdown to draw: all of it but a
  /// trailing span that has not closed yet (maths, a code span, a fence
  /// line being typed or a fence whose code has not begun, emphasis, a link
  /// or image being written, a bare list or heading marker), each held at
  /// most its `hold…` length. Code inside an open fence shows as it comes.
  /// Returns a byte offset on a scalar boundary.
  public static func streamingCut(_ b: [UInt8]) -> Int {
    let len = b.count
    var cut = len
    func hold(_ pos: Int, _ cap: Int) {
      if len - pos <= cap { cut = min(cut, pos) }
    }
    var fence: (UInt8, Int)?
    var display: Int?
    var inlineMath: Int?
    var escDisplay: Int?
    var escInline: Int?
    var code: (Int, Int)?
    var emphasis: [(UInt8, Int, Int)] = []
    var brackets: [Int] = []
    var link: (Int, Int)?
    var i = 0
    while i < len {
      // A line: fences, blank lines, markers.
      var lineEnd = i
      while lineEnd < len, b[lineEnd] != newline { lineEnd += 1 }
      let complete = lineEnd < len
      var bodyStart = i
      while bodyStart < lineEnd, b[bodyStart] == space { bodyStart += 1 }
      let body = bodyStart..<lineEnd
      let indent = bodyStart - i
      func run(_ c: UInt8) -> Int { leading(b, body, c) }
      if let (c, n) = fence {
        let trimmedBody = trimEnd(b, body)
        let closing = indent < 4 && run(c) >= n && leading(b, trimmedBody, c) == trimmedBody.count
        if closing && complete {
          fence = nil
        } else if !complete && !body.isEmpty && leading(b, body, c) == body.count {
          // A closing fence being typed: not code text.
          hold(i, holdInline)
        }
        i = lineEnd + 1
        continue
      }
      if display == nil && escDisplay == nil && indent < 4 {
        if let c = [backtick, tilde].first(where: { run($0) >= 3 }) {
          // A fence ends whatever inline span was open.
          (inlineMath, code, link, escInline) = (nil, nil, nil, nil)
          emphasis.removeAll()
          brackets.removeAll()
          // Held while being typed, and until its code has begun.
          if !complete || allWhitespace(b, (lineEnd + 1)..<len) { hold(i, holdInline) }
          fence = (c, run(c))
          i = lineEnd + 1
          continue
        }
      }
      if trim(b, i..<lineEnd).isEmpty && complete {
        // A blank line ends the paragraph: what never closed was text.
        (inlineMath, code, link) = (nil, nil, nil)
        (escInline, escDisplay) = (nil, nil)
        emphasis.removeAll()
        brackets.removeAll()
        i = lineEnd + 1
        continue
      }
      if !complete && display == nil && isBareMarker(b, body) { hold(i, holdInline) }

      // Inline, within the line.
      var j = i
      while j < lineEnd {
        let c = b[j]
        if let (_, ticks) = code {
          if c == backtick {
            let n = leading(b, j..<lineEnd, backtick)
            if n == ticks { code = nil }
            j += n
          } else {
            j += 1
          }
          continue
        }
        switch c {
        case backslash:
          let next: UInt8? = j + 1 < len ? b[j + 1] : nil
          switch next {
          case nil:
            hold(j, holdInline)
          case openBracket? where inlineMath == nil && display == nil:
            display = j
          case closeBracket? where display != nil:
            display = nil
          case openParen? where inlineMath == nil && display == nil:
            inlineMath = j
          case close? where inlineMath != nil:
            inlineMath = nil
          case dollar? where display == nil && inlineMath == nil:
            if starts(b, (j + 2)..<len, [backslash, dollar]) {
              // `\$\$`: display maths, when it starts a line.
              if escDisplay != nil {
                escDisplay = nil
              } else if trim(b, i..<j).isEmpty {
                escDisplay = j
                escInline = nil
              }
              j += 4
              continue
            }
            if escDisplay == nil {
              let after = scalar(b, at: j + 2)
              if escInline != nil {
                escInline = nil
              } else if after.map({ !$0.properties.isWhitespace && !isDigit($0) }) ?? true {
                escInline = j
              }
            }
          default:
            break
          }
          j += 2
          continue
        case dollar:
          if j + 1 < len && b[j + 1] == dollar {
            display = display == nil ? j : nil
            inlineMath = nil
            j += 2
          } else {
            if display == nil { inlineMath = inlineMath == nil ? j : nil }
            j += 1
          }
          continue
        case _ where display != nil || inlineMath != nil || escDisplay != nil || escInline != nil:
          break
        case backtick:
          let n = leading(b, j..<lineEnd, backtick)
          code = (j, n)
          j += n
          continue
        case star, underscore, tilde:
          let n = leading(b, j..<lineEnd, c)
          flank(&emphasis, c, n, j, scalar(b, before: j), scalar(b, at: j + n))
          j += n
          continue
        case openBracket:
          brackets.append(j)
        case closeBracket:
          if let open = brackets.popLast() {
            if j + 1 < len && b[j + 1] == openParen {
              link = (open, 0)
              j += 2
              continue
            } else if j + 1 >= len {
              // `](` may be next.
              brackets.append(open)
            }
          }
        case openParen:
          if let (start, depth) = link { link = (start, depth + 1) }
        case close:
          if let (start, depth) = link { link = depth == 0 ? nil : (start, depth - 1) }
        default:
          break
        }
        j += 1
      }
      if complete {
        // Inline spans and single emphasis do not run across lines here.
        (inlineMath, code, link, escInline) = (nil, nil, nil, nil)
        emphasis.removeAll { $0.1 < 2 }
        brackets.removeAll()
      }
      i = lineEnd + 1
    }
    if let p = display { hold(p, holdDisplayMath) }
    if let p = inlineMath { hold(p, holdInline) }
    if let p = escDisplay { hold(p, holdDisplayMath) }
    if let p = escInline { hold(p, holdEscapedMath) }
    if let (p, _) = code { hold(p, holdInline) }
    for (_, n, p) in emphasis { hold(p, n >= 2 ? holdStrong : holdEmphasis) }
    if let p = brackets.first { hold(p, holdInline) }
    if let (p, _) = link { hold(p, holdLink) }
    // A link is held from its `[`, an image from its `!`.
    if cut > 0 && cut < len && b[cut] == openBracket && b[cut - 1] == bang { cut -= 1 }
    return cut
  }

  /// A line that is only a list, heading or quote marker so far.
  private static func isBareMarker(_ b: [UInt8], _ body: Range<Int>) -> Bool {
    let t = trimEnd(b, body)
    if t.isEmpty { return false }
    if t.count == 1 && [dash, star, plus, greater].contains(b[t.lowerBound]) { return true }
    if t.count <= 6 && leading(b, t, hash) == t.count { return true }
    var d = t.lowerBound
    while d < t.upperBound, isDigit(b[d]) { d += 1 }
    let digits = d - t.lowerBound
    return digits > 0 && digits <= 9 && t.upperBound - d == 1 && (b[d] == dot || b[d] == close)
  }

  /// A run of `n` `c`s at `pos` between `prev` and `next` (CommonMark's
  /// flanking rules, simplified): it closes the innermost open run of the
  /// same character at least as long, or opens one.
  private static func flank(
    _ open: inout [(UInt8, Int, Int)], _ c: UInt8, _ n: Int, _ pos: Int,
    _ prev: Unicode.Scalar?, _ next: Unicode.Scalar?
  ) {
    if c == tilde && n != 2 { return }
    func space(_ s: Unicode.Scalar?) -> Bool { s.map { $0.properties.isWhitespace } ?? true }
    func punct(_ s: Unicode.Scalar?) -> Bool {
      guard let s, s.isASCII else { return false }
      let v = s.value
      return (0x21...0x2F).contains(v) || (0x3A...0x40).contains(v) || (0x5B...0x60).contains(v)
        || (0x7B...0x7E).contains(v)
    }
    func closes() -> Int? { open.lastIndex { $0.0 == c && $0.1 <= n } }
    guard next != nil else {
      // The run ends the text so far: an opener being typed.
      if space(prev) || punct(prev) {
        open.append((c, n, pos))
      } else if let index = closes() {
        open.removeSubrange(index...)
      } else {
        open.append((c, n, pos))
      }
      return
    }
    let left = !space(next) && (!punct(next) || space(prev) || punct(prev))
    let right = !space(prev) && (!punct(prev) || space(next) || punct(next))
    let canOpen: Bool
    let canClose: Bool
    switch c {
    case underscore:
      canOpen = left && (!right || punct(prev))
      canClose = right && (!left || punct(next))
    case star where n == 1:
      // A single `*` inside a word or number (`2*3`) is not emphasis often
      // enough here to wait on it.
      canOpen = left && !(prev.map(isAlphanumeric) ?? false)
      canClose = right
    default:
      canOpen = left
      canClose = right
    }
    if canClose, let index = closes() {
      open.removeSubrange(index...)
      return
    }
    if canOpen { open.append((c, n, pos)) }
  }

  // MARK: Bytes

  static let newline = UInt8(ascii: "\n")
  static let space = UInt8(ascii: " ")
  static let tab = UInt8(ascii: "\t")
  static let backtick = UInt8(ascii: "`")
  static let tilde = UInt8(ascii: "~")
  static let dollar = UInt8(ascii: "$")
  static let dollars = [dollar, dollar]
  static let backslash = UInt8(ascii: "\\")
  static let openBracket = UInt8(ascii: "[")
  static let closeBracket = UInt8(ascii: "]")
  static let openParen = UInt8(ascii: "(")
  static let close = UInt8(ascii: ")")
  static let star = UInt8(ascii: "*")
  static let underscore = UInt8(ascii: "_")
  static let pipe = UInt8(ascii: "|")
  static let dash = UInt8(ascii: "-")
  static let plus = UInt8(ascii: "+")
  static let dot = UInt8(ascii: ".")
  static let hash = UInt8(ascii: "#")
  static let greater = UInt8(ascii: ">")
  static let bang = UInt8(ascii: "!")

  static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
  static func isDigit(_ s: Unicode.Scalar) -> Bool { s.isASCII && isDigit(UInt8(s.value)) }

  static func isAlphanumeric(_ s: Unicode.Scalar) -> Bool {
    s.properties.isAlphabetic || s.properties.numericType != nil
  }

  /// How many `c`s `range` starts with.
  static func leading(_ b: [UInt8], _ range: Range<Int>, _ c: UInt8) -> Int {
    var n = range.lowerBound
    while n < range.upperBound, b[n] == c { n += 1 }
    return n - range.lowerBound
  }

  static func starts(_ b: [UInt8], _ range: Range<Int>, _ prefix: [UInt8]) -> Bool {
    guard range.count >= prefix.count else { return false }
    for (k, byte) in prefix.enumerated() where b[range.lowerBound + k] != byte { return false }
    return true
  }

  static func contains(_ b: [UInt8], _ range: Range<Int>, _ needle: [UInt8]) -> Bool {
    guard range.count >= needle.count else { return false }
    for start in range.lowerBound...(range.upperBound - needle.count)
    where starts(b, start..<range.upperBound, needle) {
      return true
    }
    return false
  }

  /// The scalar starting at `i`, or nil at the end.
  static func scalar(_ b: [UInt8], at i: Int) -> Unicode.Scalar? {
    guard i < b.count else { return nil }
    var iterator = b[i..<scalarEnd(b, i)].makeIterator()
    var decoder = UTF8()
    if case .scalarValue(let s) = decoder.decode(&iterator) { return s }
    return nil
  }

  /// The scalar ending at `i`, or nil at the start.
  static func scalar(_ b: [UInt8], before i: Int) -> Unicode.Scalar? {
    guard i > 0 else { return nil }
    var start = i - 1
    while start > 0, b[start] & 0xC0 == 0x80 { start -= 1 }
    return scalar(b, at: start)
  }

  /// Where the scalar starting at `i` ends.
  static func scalarEnd(_ b: [UInt8], _ i: Int) -> Int {
    var end = i + 1
    while end < b.count, b[end] & 0xC0 == 0x80 { end += 1 }
    return end
  }

  static func isWhitespaceStart(_ b: [UInt8], _ i: Int) -> Bool {
    if b[i] < 0x80 { return [space, tab, newline, 0x0B, 0x0C, 0x0D].contains(b[i]) }
    return scalar(b, at: i)?.properties.isWhitespace ?? false
  }

  /// Whether `range` holds only white space (Rust's `trim().is_empty()`),
  /// stopping at the first character that is not: never a scan of the
  /// answer's trailing white space.
  static func allWhitespace(_ b: [UInt8], _ range: Range<Int>) -> Bool {
    var k = range.lowerBound
    while k < range.upperBound {
      if !isWhitespaceStart(b, k) { return false }
      k = scalarEnd(b, k)
    }
    return true
  }

  /// `range` without white space at either end (Unicode's, as Rust's
  /// `trim`).
  static func trim(_ b: [UInt8], _ range: Range<Int>) -> Range<Int> {
    var start = range.lowerBound
    while start < range.upperBound, isWhitespaceStart(b, start) { start = scalarEnd(b, start) }
    return trimEnd(b, start..<range.upperBound)
  }

  static func trimEnd(_ b: [UInt8], _ range: Range<Int>) -> Range<Int> {
    var end = range.upperBound
    while end > range.lowerBound {
      var start = end - 1
      while start > range.lowerBound, b[start] & 0xC0 == 0x80 { start -= 1 }
      guard isWhitespaceStart(b, start) else { break }
      end = start
    }
    return range.lowerBound..<end
  }
}
