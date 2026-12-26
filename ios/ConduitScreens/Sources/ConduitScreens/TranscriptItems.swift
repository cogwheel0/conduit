import ConduitProtocol

/// One item of the transcript's list: the unit the list recycles. A row
/// becomes several: its question (with its files and held caption), its
/// model header, each stable chunk of each markdown part, each block, its
/// bar and its follow-ups. Ids are `<message id>/<piece>` and only grow at
/// the end while an answer streams.
public struct TranscriptItem: Equatable, Sendable, Identifiable {
  public enum Content: Equatable, Sendable {
    case question(String)
    /// A question's attachments, above it.
    case questionFiles([ChatFileDto])
    /// Under a question the server holds until the reply before it ends.
    case held
    /// Under a question sent from the page that did not go.
    case notSent(NotSent)
    case header(String)
    /// A stable chunk of markdown; settled once it can no longer change.
    case chunk(String, settled: Bool)
    /// A block's one-line row (a disclosure, the error, the files), open
    /// or not.
    case block(MessageBlockDto, open: Bool)
    /// An open block's body that is not markdown (tool calls, code runs,
    /// the status timeline), in one item.
    case blockBody(MessageBlockDto)
    /// Under an opened sub-agent report: Thread, which opens the sub-agent's
    /// own chat, by its id.
    case thread(String)
    case aside(TranscriptRow.Aside)
    /// A Compare Models answer's columns, or a running answer's own Stop.
    case columns(TranscriptColumns)
    /// The line over a merged response, whose words follow as chunks.
    case merged(running: Bool)
    /// An HTML or web page embed's card, an answer's or a tool call's.
    case embed(EmbedDto, tool: Bool)
    /// The row of a page the answer made on the server.
    case artifact(MadeArtifactDto)
    case thinking
    /// An answer waiting in the offline queue, in the answer's place.
    case queued(QueuedCompletionDto)
    /// The action row, with what it shows of its row: drawn again when the
    /// version shown or its sources change.
    case bar(TranscriptRow.Pager?, sources: [ChatSourceDto], actions: BarActions)
    case followUps([String])
  }

  public var id: String
  public var row: String
  public var content: Content
}

extension TranscriptRow {
  /// The piece part `index` is, for the ids of its items. What is open goes
  /// by that id, and an answer's files arrive above its other parts while it
  /// streams, so they take no number from them.
  func piece(_ index: Int) -> String {
    if case .block(let first)? = parts.first, first.kind == .files {
      return index == 0 ? "shown" : "p\(index - 1)"
    }
    return "p\(index)"
  }
}

public enum TranscriptItems {
  /// Whether chunk `k` of `count` in an answer's text can no longer change.
  /// Every chunk but the last is. The last is once the answer is not live,
  /// or once it has finished and its paced text has caught up (`caughtUp`
  /// nil when it is not paced): `live` also means "not read back from the
  /// server yet", which may never come.
  static func settled(chunk k: Int, of count: Int, live: Bool, finished: Bool, caughtUp: Bool?) -> Bool {
    !live || k < count - 1 || (finished && caughtUp != false)
  }

  /// The items of `rows`, in order. A live row's paced part shows the chunks
  /// `paced` gives for it (what the pace has released); every other
  /// markdown part is chunked whole. A block whose item id is in `open`
  /// shows its body under it.
  public static func items(
    _ rows: [TranscriptRow], paced: [String: LivePace] = [:], open: Set<String> = [],
    chunker: (String) -> [String] = chunks
  ) -> [TranscriptItem] {
    var items: [TranscriptItem] = []
    for row in rows {
      func add(_ piece: String, _ content: TranscriptItem.Content) {
        items.append(TranscriptItem(id: "\(row.id)/\(piece)", row: row.id, content: content))
      }
      func add(block: MessageBlockDto, _ piece: String) {
        let isOpen = open.contains("\(row.id)/\(piece)") && Self.opens(block)
        add(piece, .block(block, open: isOpen))
        guard isOpen else { return }
        if let body = Self.markdownBody(block) {
          // A report with no result text opens to its Thread alone.
          let chunks = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : chunker(body)
          for (k, chunk) in chunks.enumerated() {
            add("\(piece)/b\(k)", .chunk(chunk, settled: true))
          }
        } else {
          add("\(piece)/x", .blockBody(block))
        }
        if let chat = ServerWrittenRows.threadChat(block) { add("\(piece)/thread", .thread(chat)) }
      }
      func add(embeds: [EmbedDto], tool: Bool, _ piece: String) {
        for (k, embed) in embeds.enumerated() {
          if let content = Self.embed(embed, tool: tool) { add("\(piece)/e\(k)", content) }
        }
      }
      if !row.files.isEmpty { add("files", .questionFiles(row.files)) }
      if let header = row.header { add("h", .header(header)) }
      // Where the chat was compacted: above the message, as Open WebUI's
      // own page has it.
      if let summary = row.contextSummary { add(block: MessageBlockDto(kind: .compaction, summary: summary), "cs") }
      // A merged response above the columns it was made from.
      if let merged = row.merged {
        add("m", .merged(running: merged.running))
        let chunks = chunker(merged.text)
        for (k, chunk) in chunks.enumerated() {
          add("m/c\(k)", .chunk(chunk, settled: !merged.running || k < chunks.count - 1))
        }
      }
      if let columns = row.columns { add("cols", .columns(columns)) }
      for (index, part) in row.parts.enumerated() {
        switch part {
        case .plain(let text): add(row.piece(index), .question(text))
        case .aside(let aside): add(row.piece(index), .aside(aside))
        case .thinking: add(row.piece(index), .thinking)
        case .queued(let queued): add(row.piece(index), .queued(queued))
        case .block(let block) where block.kind == .embeds:
          add(embeds: block.embeds ?? [], tool: false, row.piece(index))
        case .block(let block) where block.kind == .madeArtifacts:
          for artifact in block.madeArtifacts ?? [] {
            add("\(row.piece(index))/a\(artifact.id)", .artifact(artifact))
          }
        case .block(let block):
          add(block: block, row.piece(index))
          // A done call's embeds, under its line, open or not, as
          // Flutter's page has them.
          for (c, call) in (block.calls ?? []).enumerated() where !call.pending {
            add(embeds: call.shownEmbeds, tool: true, "\(row.piece(index))/t\(c)")
          }
        case .markdown(let text):
          let chunks: [String]
          if row.live, let pace = paced[row.id], pace.part == index {
            chunks = pace.chunks()
          } else {
            chunks = chunker(text)
          }
          for (k, chunk) in chunks.enumerated() {
            let caughtUp = row.live ? paced[row.id].map { $0.part == index ? $0.caughtUp : true } : nil
            add(
              "\(row.piece(index))/c\(k)",
              .chunk(
                chunk, settled: settled(chunk: k, of: chunks.count, live: row.live, finished: row.finished, caughtUp: caughtUp)
              ))
          }
        }
      }
      if row.held { add("held", .held) }
      if let reason = row.notSent { add("notSent", .notSent(reason)) }
      // No action row while the answer waits in the offline queue, as
      // Flutter's footer (and the follow-ups) have it.
      let queued = row.parts.contains { if case .queued = $0 { true } else { false } }
      if row.ownsBar && row.finished && !queued { add("bar", .bar(row.pager, sources: row.sources, actions: row.bar)) }
      if !row.followUps.isEmpty { add("f", .followUps(row.followUps)) }
    }
    return items
  }

  /// What an embed shows as: an HTML or web page embed a card, an MCP App
  /// a step-aside row; nothing for an empty page or a kind this build does
  /// not know.
  static func embed(_ embed: EmbedDto, tool: Bool) -> TranscriptItem.Content? {
    switch embed.kind {
    case .html, .url:
      (embed.source ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .embed(embed, tool: tool)
    case .mcpApp: .aside(.mcpApp(embed.app?.toolName ?? ""))
    case .unknown: nil
    }
  }

  /// Whether a block's row opens to show more.
  public static func opens(_ block: MessageBlockDto) -> Bool {
    switch block.kind {
    // A command opens to its output, or to "No output".
    case .details where ServerWrittenRows.isCommand(block): true
    // A report that names its chat opens to its Thread, with no result too.
    case .details where ServerWrittenRows.threadChat(block) != nil: true
    case .reasoning, .details: !(block.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .toolCalls: !(block.calls ?? []).isEmpty
    case .status: (block.statuses?.count ?? 0) > 1
    case .codeInterpreter, .codeExecution: true
    // Done, with a summary to show.
    case .compaction:
      block.pending != true && block.isError != true
        && !(block.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    default: false
    }
  }

  /// An open block's body when it is markdown, chunked as an answer is.
  static func markdownBody(_ block: MessageBlockDto) -> String? {
    switch block.kind {
    case .reasoning: block.body
    case .details: ServerWrittenRows.isTimer(block) || ServerWrittenRows.isCommand(block) ? nil : block.body
    default: nil
    }
  }

  public static func chunkId(_ row: TranscriptRow, part: Int, chunk: Int) -> String {
    "\(row.id)/\(row.piece(part))/c\(chunk)"
  }

  /// `markdown` split as the Mac splits it (`stable_chunks`).
  public static func chunks(_ markdown: String) -> [String] {
    let bytes = Array(markdown.utf8)
    var start = 0
    return StreamMarkdown.stableChunks(bytes).map { length in
      defer { start += length }
      return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
    }
  }
}

// MARK: Pace

/// A live answer's paced part: the last markdown part of its row, released
/// by `StreamPace`, and its stable chunks so far.
public struct LivePace: Equatable, Sendable {
  /// Which part is paced (the row's last, when it is markdown).
  var part: Int?
  var bytes: [UInt8] = []
  /// The paced part's text `bytes` were taken from.
  var lastText = ""
  var pace: StreamPace
  var shown = 0
  /// Where each chunk of what is shown starts; the last is the growing one.
  var chunkStarts = [0]
  var caughtUp = false
  /// Every split of the whole text is kept: the answer has ended.
  var allKept = false

  /// What changed in the paced part: its chunks from `from` on (those
  /// before it are as they were), and how many it has now.
  public struct Change: Equatable, Sendable {
    var part: Int
    var chunks: [String]
    var from: Int
    var count: Int
  }

  /// The streaming cut, kept for the text and end it was found for: an
  /// unchanged text is not scanned again each frame.
  struct Cut: Equatable, Sendable {
    var count: Int
    var done: Bool
    var target: Int
  }
  var cut: Cut?
  /// Caught up with an answer that has paused: nothing to step until a new
  /// frame or its end comes (`wake`).
  var waiting = false

  /// Whether the display link should step it.
  var wantsFrames: Bool { !caughtUp && !waiting }

  /// A new frame or its end came: step again.
  mutating func wake() { waiting = false }

  /// Whether the answer a live row draws has ended: the row's own word, as
  /// a Compare Models row may draw a column other than its own answer.
  static func done(_ row: TranscriptRow?) -> Bool { row?.finished ?? true }

  init(row: TranscriptRow, now: Double) {
    pace = StreamPace([], target: 0, now: now)
    restart(row: row, now: now)
  }

  static func pacedPart(_ row: TranscriptRow) -> (Int, String)? {
    guard let last = row.parts.indices.last, case .markdown(let text) = row.parts[last] else { return nil }
    return (last, text)
  }

  static func sameShape(_ a: TranscriptRow, _ b: TranscriptRow) -> Bool {
    zip(a.parts, b.parts).allSatisfy { pair in
      switch pair {
      case (.markdown, .markdown), (.plain, .plain), (.block, .block), (.aside, .aside),
        (.thinking, .thinking):
        true
      default: false
      }
    }
  }

  /// Whether a live row's new state needs its items built again, rather
  /// than its paced text growing on the display link.
  static func needsRebuild(old: TranscriptRow?, new row: TranscriptRow, pace: LivePace?) -> Bool {
    guard let old else { return true }
    if old.parts.count != row.parts.count || !sameShape(old, row) || pace?.replaced(by: row) == true {
      return true
    }
    // A part the pace does not draw changed (a correction rewrote it).
    return zip(old.parts, row.parts).enumerated().contains { index, pair in
      index != pace?.part && pair.0 != pair.1
    }
  }

  /// Whether `row`'s paced text no longer starts with what is shown.
  func replaced(by row: TranscriptRow) -> Bool {
    guard let (index, text) = Self.pacedPart(row), index == part else { return true }
    return !pace.extends(Array(text.utf8))
  }

  mutating func restart(row: TranscriptRow, now: Double) {
    guard let (index, text) = Self.pacedPart(row) else {
      part = nil
      caughtUp = true
      return
    }
    part = index
    lastText = text
    bytes = Array(text.utf8)
    pace = StreamPace(bytes, target: StreamMarkdown.streamingCut(bytes), now: now)
    shown = pace.shown
    chunkStarts = [0]
    allKept = false
    advanceChunks(final: false)
    caughtUp = false
    cut = nil
    waiting = false
  }

  /// Moves on to `now`; the change to draw, if anything moved.
  mutating func step(row: TranscriptRow?, done: Bool, now: Double) -> Change? {
    guard let row, let part, let (index, text) = Self.pacedPart(row), index == part else { return nil }
    // The row's text is read again only when the row changed: an unchanged
    // string compares by its storage at once. A frame may rewrite text it
    // has not shown yet, at the same length, so any change takes the new
    // bytes.
    if text != lastText {
      lastText = text
      bytes = Array(text.utf8)
      cut = nil
    }
    let target: Int
    if let cut, cut.count == bytes.count, cut.done == done {
      target = cut.target
    } else {
      target = pace.target(bytes, done: done)
      cut = Cut(count: bytes.count, done: done, target: target)
    }
    let next = pace.step(bytes, target: target, done: done, now: now)
    caughtUp = done && next >= bytes.count
    waiting = !done && next >= target
    guard next != shown || (caughtUp && !allKept) else { return nil }
    shown = next
    let before = chunkStarts.count
    advanceChunks(final: caughtUp)
    allKept = caughtUp
    let from = before - 1
    return Change(part: part, chunks: chunks(from: from), from: from, count: chunkStarts.count)
  }

  /// Chunks only change at the end: only what follows the last kept start
  /// is split again, by the rule the whole settled answer is split by (the
  /// short-text shortcut applies to the whole answer only). A split is kept
  /// only once the line after it is whole: until then `1` may be prose or
  /// the start of `1. item`, and the split depends on which. At the end
  /// (`final`) every split of the whole text is kept.
  private mutating func advanceChunks(final: Bool) {
    guard let last = chunkStarts.last, last < shown else { return }
    var start = last
    let tail = Array(bytes[last..<shown])
    for length in StreamMarkdown.stableChunks(tail, shortcut: last == 0).dropLast() {
      start += length
      guard final || Self.lineAfterIsWhole(bytes, start, shown) else { break }
      chunkStarts.append(start)
    }
  }

  /// Whether the first line with something on it at or after `at` ends
  /// before `end`. Steps by scalar, as the chunker's `trim` does, so a line
  /// of only a non-breaking space is blank to both.
  static func lineAfterIsWhole(_ bytes: [UInt8], _ at: Int, _ end: Int) -> Bool {
    var i = at
    var blank = true
    while i < end {
      if bytes[i] == StreamMarkdown.newline {
        if !blank { return true }
      } else if !StreamMarkdown.isWhitespaceStart(bytes, i) {
        blank = false
      }
      i = StreamMarkdown.scalarEnd(bytes, i)
    }
    return false
  }

  func chunks(from: Int = 0) -> [String] {
    chunkStarts.indices.dropFirst(max(0, from)).map { k in
      let end = k + 1 < chunkStarts.count ? chunkStarts[k + 1] : shown
      return String(decoding: bytes[chunkStarts[k]..<end], as: UTF8.self)
    }
  }
}
