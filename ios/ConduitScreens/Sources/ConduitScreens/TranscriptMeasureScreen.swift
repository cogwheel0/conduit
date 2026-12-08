#if os(iOS)
  import ConduitProtocol
  import UIKit
  import os

  /// The app's open chat drawn with candidate 1 of the native chat page
  /// (a compositional-list `UICollectionView`, self-sizing cells, one
  /// TextKit 2 text view per stable chunk), to measure on a device which
  /// list and parser the real page uses. Debug and profile builds only: the
  /// Runner reaches it from the debug placeholder under DEBUG or
  /// CONDUIT_PROFILE. Its English labels are debug text, not app strings,
  /// and it logs counts, bytes, ms and MB only (`[chat-measure] …`).
  @MainActor
  public enum TranscriptMeasureScreen {
    /// The prompt Send sends: the local Open WebUI rig's fake model answers
    /// it with its 32K "long" answer; the steady-rate model answers anything
    /// with its survey.
    public static let prompt = "Write a long survey of the tides"

    public static func make(
      client: ScreenHostClient, meter: WireMeter?, signposter: OSSignposter = .disabled
    ) -> UIViewController {
      let controller = TranscriptMeasureController(
        model: TranscriptModel(client: client), meter: meter, signposter: signposter)
      controller.navigationItem.title = "Transcript (measure)"
      controller.navigationItem.largeTitleDisplayMode = .never
      return controller
    }
  }

  // MARK: The screen

  @MainActor
  final class TranscriptMeasureController: UIViewController, UICollectionViewDelegate {
    private let model: TranscriptModel
    private let meter: WireMeter?
    private let signposter: OSSignposter
    private var collectionView: TranscriptCollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let readout = UILabel()
    private let renderer = ChunkRenderer()
    private var shown: [String: TranscriptRow] = [:]
    private var paces: [String: LivePace] = [:]
    /// Keeps the trailing edge in view while an answer grows.
    private var following = true
    private let monitorWasRunning = MeasureMonitor.shared.isRunning

    // Measuring.
    private var started = CACurrentMediaTime()
    private var steps: [String: Double] = [:]
    private var firstRowsLogged = false
    private var topLogged = false
    private var answerStart: [String: [String: WireMeter.Count]] = [:]

    init(model: TranscriptModel, meter: WireMeter?, signposter: OSSignposter) {
      self.model = model
      self.meter = meter
      self.signposter = signposter
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      MeasureMonitor.log(MeasureMonitor.footprintLine("fresh"))
      setUpList()
      setUpReadout()
      navigationItem.rightBarButtonItems = [
        UIBarButtonItem(
          title: "Send", primaryAction: UIAction { [weak self] _ in self?.sendPrompt() }),
        UIBarButtonItem(
          title: "Mark", primaryAction: UIAction { _ in MeasureMonitor.log(MeasureMonitor.footprintLine("mark")) }),
        UIBarButtonItem(
          title: "Parse", primaryAction: UIAction { [weak self] _ in self?.parseSpike() }),
      ]
      meter?.onReply { reply in
        guard reply.method == Methods.ChatsGet.name else { return }
        MeasureMonitor.log(
          String(
            format: "get bytes=%d parse=%.1fms decode=%.1fms", reply.bytes, reply.parseSeconds * 1000,
            reply.decodeSeconds * 1000))
      }
      model.onRows = { [weak self] in self?.rowsChanged() }
      model.onLive = { [weak self] in self?.liveChanged($0) }
      model.onMilestone = { [weak self] in self?.milestone($0) }
      let monitor = MeasureMonitor.shared
      monitor.phase = { [weak self] in self?.phase ?? .away }
      monitor.onFrame = { [weak self] in self?.tick($0) }
      monitor.onSecond = { [weak self] in self?.readout.text = self?.readoutText($0) }
      monitor.start()
      started = CACurrentMediaTime()
      Task { await model.start() }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
      let monitor = MeasureMonitor.shared
      monitor.logTotals()
      monitor.phase = { .away }
      monitor.onFrame = nil
      monitor.onSecond = nil
      if !monitorWasRunning { monitor.stop() }
      meter?.onReply(nil)
      Task { await model.stop() }
    }

    private var phase: FrameCounter.Phase {
      let streaming = model.live.values.contains { !$0.ended } || paces.values.contains { !$0.caughtUp }
      let flinging = collectionView.isTracking || collectionView.isDecelerating
      switch (streaming, flinging) {
      case (true, true): return .streamFling
      case (true, false): return .stream
      case (false, true): return .fling
      case (false, false): return .idle
      }
    }

    // MARK: List

    private func setUpList() {
      let configuration = {
        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.showsSeparators = false
        return configuration
      }()
      let layout = TranscriptLayout { _, environment in
        NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
      }
      collectionView = TranscriptCollectionView(frame: view.bounds, collectionViewLayout: layout)
      layout.keepsBottom = { [weak self] in self?.following ?? false }
      collectionView.keepsBottom = { [weak self] in self?.following ?? false }
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.selfSizingInvalidation = .enabledIncludingConstraints
      collectionView.delegate = self
      view.addSubview(collectionView)
      let registration = UICollectionView.CellRegistration<TranscriptCell, String> {
        [weak self] cell, _, id in
        guard let self, let row = self.shown[id] else { return }
        cell.show(row, renderer: self.renderer, pace: self.paces[id])
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
      }
    }

    private func setUpReadout() {
      readout.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
      readout.numberOfLines = 3
      readout.text = "starting"
      let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
      bar.translatesAutoresizingMaskIntoConstraints = false
      readout.translatesAutoresizingMaskIntoConstraints = false
      bar.contentView.addSubview(readout)
      view.addSubview(bar)
      NSLayoutConstraint.activate([
        bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        readout.topAnchor.constraint(equalTo: bar.contentView.topAnchor, constant: 4),
        readout.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor, constant: -4),
        readout.leadingAnchor.constraint(equalTo: bar.contentView.layoutMarginsGuide.leadingAnchor),
        readout.trailingAnchor.constraint(equalTo: bar.contentView.layoutMarginsGuide.trailingAnchor),
      ])
      collectionView.contentInset.top = 44
    }

    private func readoutText(_ tick: String) -> String {
      let status: String
      switch model.status {
      case .starting: status = "starting"
      case .newChat: status = "new chat"
      case .loading: status = "loading"
      case .ready: status = "\(model.rows.count) rows"
      case .failed(let code): status = "failed \(code.rawValue)"
      }
      let total = MeasureMonitor.shared.counter.totals.values.reduce(into: [0, 0, 0]) { sum, tally in
        for k in 0..<3 { sum[k] += tally.over[k] }
      }
      return "\(status), following \(following)\n\(tick.replacingOccurrences(of: "tick ", with: ""))\n"
        + "since open over24/33/50 \(total[0])/\(total[1])/\(total[2])"
    }

    private func rowsChanged() {
      let interval = signposter.beginInterval("transcript.apply", id: signposter.makeSignpostID())
      defer { signposter.endInterval("transcript.apply", interval) }
      var changed: [String] = []
      var next: [String: TranscriptRow] = [:]
      for row in model.rows {
        next[row.id] = row
        if let old = shown[row.id], old != row { changed.append(row.id) }
        if row.live, paces[row.id] == nil { paces[row.id] = LivePace(row: row, now: CACurrentMediaTime()) }
      }
      for id in paces.keys where next[id]?.live != true { paces[id] = nil }
      shown = next
      var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
      snapshot.appendSections([0])
      snapshot.appendItems(model.rows.map(\.id))
      snapshot.reconfigureItems(changed.filter { snapshot.indexOfItem($0) != nil })
      let first = !firstRowsLogged && !model.rows.isEmpty
      dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
        guard let self, first else { return }
        self.firstRowsLogged = true
        self.collectionView.layoutIfNeeded()
        self.scrollToEnd()
        self.collectionView.layoutIfNeeded()
        let now = CACurrentMediaTime()
        MeasureMonitor.log(
          String(
            format: "first-row ms=%.0f open=%.0f subscribe=%.0f get=%.0f rows=%d",
            (now - self.started) * 1000, (self.steps["opened"] ?? 0) * 1000,
            (self.steps["subscribed"] ?? 0) * 1000, (self.steps["fetched"] ?? 0) * 1000,
            self.model.rows.count))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
          MeasureMonitor.log(MeasureMonitor.footprintLine("open"))
        }
      }
    }

    private func liveChanged(_ id: String) {
      guard let row = model.rows.first(where: { $0.id == id }) else { return }
      let old = shown[id]
      shown[id] = row
      if paces[id] == nil { paces[id] = LivePace(row: row, now: CACurrentMediaTime()) }
      // Only a change of shape (a block came or went) reconfigures the row;
      // the paced text grows on the display link.
      if old?.parts.count != row.parts.count || old.map({ !LivePace.sameShape($0, row) }) ?? true
        || paces[id]?.replaced(by: row) == true
      {
        paces[id]?.restart(row: row)
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(id) != nil {
          snapshot.reconfigureItems([id])
          dataSource.apply(snapshot, animatingDifferences: false)
        }
      }
    }

    /// Each display frame: every live answer's paced text moves on, and only
    /// its row's last chunk is laid out again.
    private func tick(_ now: Double) {
      guard !paces.isEmpty else { return }
      let interval = signposter.beginInterval("transcript.tick", id: signposter.makeSignpostID())
      defer { signposter.endInterval("transcript.tick", interval) }
      for (id, var pace) in paces {
        let done = model.live[id]?.ended ?? true
        guard let change = pace.step(row: shown[id], done: done, now: now) else {
          paces[id] = pace
          continue
        }
        paces[id] = pace
        guard let index = dataSource.indexPath(for: id),
          let cell = collectionView.cellForItem(at: index) as? TranscriptCell
        else { continue }
        cell.showPaced(change, renderer: renderer)
      }
    }

    private func milestone(_ milestone: TranscriptModel.Milestone) {
      let since = CACurrentMediaTime() - started
      switch milestone {
      case .opened: steps["opened"] = since
      case .subscribed: steps["subscribed"] = since
      case .fetched(let messages):
        if steps["fetched"] == nil { steps["fetched"] = since }
        MeasureMonitor.log("get messages=\(messages)")
      case .started(let id):
        answerStart[id] = meter?.eventCounts ?? [:]
        following = true
      case .ended(let id):
        let before = answerStart.removeValue(forKey: id) ?? [:]
        let after = meter?.eventCounts ?? [:]
        func diff(_ name: String) -> WireMeter.Count {
          let a = after[name] ?? .init()
          let b = before[name] ?? .init()
          return .init(frames: a.frames - b.frames, bytes: a.bytes - b.bytes)
        }
        let all = after.keys.reduce(into: WireMeter.Count()) { sum, name in
          let d = diff(name)
          sum.frames += d.frames
          sum.bytes += d.bytes
        }
        let delta = diff(EventNames.turnDelta)
        let blocks = diff(EventNames.turnBlocks)
        let chars = model.live[id]?.finalText?.utf16.count ?? 0
        MeasureMonitor.log(
          "answer bytes=\(all.bytes) frames=\(all.frames) deltaBytes=\(delta.bytes) deltaFrames=\(delta.frames) blocksBytes=\(blocks.bytes) blocksFrames=\(blocks.frames) chars=\(chars)"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
          MeasureMonitor.log(MeasureMonitor.footprintLine("after"))
        }
      }
    }

    private func sendPrompt() {
      Task {
        do {
          try await model.send(TranscriptMeasureScreen.prompt)
          MeasureMonitor.log("send ok")
        } catch {
          MeasureMonitor.log("send failed \((error as? RpcError)?.code.rawValue ?? "other")")
        }
      }
    }

    /// The on-device half of the parser spike: Foundation's parse, the
    /// rows' segments and TextKit 2 layout of the invented 32K answer at
    /// this screen's width, the median of five.
    private func parseSpike() {
      let width = collectionView.bounds.width - 32
      let text = TranscriptSample.longAnswer
      let style = TranscriptMarkdown.Style.standard
      func median(_ body: () -> Void) -> Double {
        var times: [Double] = []
        for _ in 0..<5 {
          let start = CACurrentMediaTime()
          body()
          times.append((CACurrentMediaTime() - start) * 1000)
        }
        return times.sorted()[2]
      }
      let options = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false, interpretedSyntax: .full,
        failurePolicy: .returnPartiallyParsedIfPossible)
      let parse = median { _ = try? AttributedString(markdown: text, options: options) }
      let segments = median { _ = TranscriptMarkdown.segments(text, style: style) }
      let texts = TranscriptMarkdown.segments(text, style: style).compactMap {
        if case .text(let t) = $0 { t } else { nil }
      }
      let layout = median { for t in texts { _ = Self.layOut(t, width: width) } }
      let bytes = Array(text.utf8)
      var start = 0
      let chunks = StreamMarkdown.stableChunks(bytes).map { length -> String in
        defer { start += length }
        return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
      }
      var perChunk: [Double] = []
      for chunk in chunks {
        let t0 = CACurrentMediaTime()
        for segment in TranscriptMarkdown.segments(chunk, style: style) {
          if case .text(let t) = segment { _ = Self.layOut(t, width: width) }
        }
        perChunk.append((CACurrentMediaTime() - t0) * 1000)
      }
      perChunk.sort()
      MeasureMonitor.log(
        String(
          format:
            "parse foundation chars=%d parse=%.2fms parse+segments=%.2fms layout=%.2fms chunks=%d chunk-p50=%.2fms chunk-max=%.2fms",
          text.utf16.count, parse, segments, layout, chunks.count, perChunk[perChunk.count / 2],
          perChunk.last ?? 0))
    }

    static func layOut(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
      let storage = NSTextContentStorage()
      let manager = NSTextLayoutManager()
      storage.addTextLayoutManager(manager)
      let container = NSTextContainer(size: CGSize(width: width, height: 0))
      container.lineFragmentPadding = 0
      manager.textContainer = container
      storage.attributedString = text
      manager.ensureLayout(for: manager.documentRange)
      return manager.usageBoundsForTextContainer.height
    }

    private func scrollToEnd() {
      collectionView.contentOffset.y = collectionView.bottomOffset
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      following = false
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard !topLogged, firstRowsLogged,
        scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 1
      else { return }
      topLogged = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        MeasureMonitor.log(MeasureMonitor.footprintLine("top"))
      }
    }

    /// Back at the end, the list follows again.
    private func settle() {
      following = collectionView.contentOffset.y >= collectionView.bottomOffset - 40
    }
  }

  // MARK: Layout

  /// Keeps the trailing edge in view while following: corrected in the
  /// same layout pass that grew the content, before Core Animation commits.
  final class TranscriptCollectionView: UICollectionView {
    var keepsBottom: () -> Bool = { false }

    var bottomOffset: CGFloat {
      max(
        -adjustedContentInset.top,
        contentSize.height - bounds.height + adjustedContentInset.bottom)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard keepsBottom(), !isTracking, !isDecelerating else { return }
      let y = bottomOffset
      if abs(contentOffset.y - y) > 0.5 { contentOffset.y = y }
    }
  }

  /// When a row above what is in view changes height (it measured itself
  /// for the first time, or it grew), what is in view stays still: the
  /// change is taken out of the content offset in the same invalidation.
  final class TranscriptLayout: UICollectionViewCompositionalLayout {
    var keepsBottom: () -> Bool = { false }

    override func invalidationContext(
      forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
      withOriginalAttributes original: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
      let context = super.invalidationContext(
        forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
      guard let collectionView, !keepsBottom() else { return context }
      let delta = preferred.frame.height - original.frame.height
      let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      if delta != 0, original.frame.maxY <= top {
        context.contentOffsetAdjustment.y += delta
      }
      return context
    }
  }

  // MARK: Pace

  /// A live answer's paced part: the last markdown part of its row, released
  /// by `StreamPace`, and its stable chunks so far.
  struct LivePace {
    /// Which part is paced (the row's last, when it is markdown).
    var part: Int?
    var bytes: [UInt8] = []
    var pace: StreamPace
    var shown = 0
    /// Where each chunk of what is shown starts; the last is the growing one.
    var chunkStarts = [0]
    var caughtUp = false

    /// What changed in the paced part: its chunks, from `from` on.
    struct Change {
      var part: Int
      var chunks: [String]
      var from: Int
    }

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
        case (.markdown, .markdown), (.note, .note), (.plain, .plain): true
        default: false
        }
      }
    }

    /// Whether `row`'s paced text no longer starts with what is shown.
    func replaced(by row: TranscriptRow) -> Bool {
      guard let (index, text) = Self.pacedPart(row), index == part else { return true }
      return !pace.extends(Array(text.utf8))
    }

    mutating func restart(row: TranscriptRow, now: Double = CACurrentMediaTime()) {
      guard let (index, text) = Self.pacedPart(row) else {
        part = nil
        caughtUp = true
        return
      }
      part = index
      bytes = Array(text.utf8)
      pace = StreamPace(bytes, target: StreamMarkdown.streamingCut(bytes), now: now)
      shown = pace.shown
      chunkStarts = [0]
      advanceChunks()
      caughtUp = false
    }

    /// Moves on to `now`; the change to draw, if anything moved.
    mutating func step(row: TranscriptRow?, done: Bool, now: Double) -> Change? {
      guard let row, let part, let (index, text) = Self.pacedPart(row), index == part else { return nil }
      if text.utf8.count != bytes.count { bytes = Array(text.utf8) }
      let target = pace.target(bytes, done: done)
      let next = pace.step(bytes, target: target, done: done, now: now)
      caughtUp = done && next >= bytes.count
      guard next != shown else { return nil }
      shown = next
      let before = chunkStarts.count
      advanceChunks()
      return Change(part: part, chunks: chunks(), from: before - 1)
    }

    /// Chunks only change at the end: only what follows the last start is
    /// split again.
    private mutating func advanceChunks() {
      guard let last = chunkStarts.last, last < shown else { return }
      var start = last
      for length in StreamMarkdown.stableChunks(Array(bytes[last..<shown])).dropLast() {
        start += length
        chunkStarts.append(start)
      }
    }

    func chunks() -> [String] {
      chunkStarts.indices.map { k in
        let end = k + 1 < chunkStarts.count ? chunkStarts[k + 1] : shown
        return String(decoding: bytes[chunkStarts[k]..<end], as: UTF8.self)
      }
    }
  }

  // MARK: Rows

  /// Renders chunks of markdown into segments, keeping settled chunks' by
  /// their text.
  @MainActor
  final class ChunkRenderer {
    let style = TranscriptMarkdown.Style.standard
    private let cache = NSCache<NSString, Box>()

    final class Box {
      let segments: [TranscriptMarkdown.Segment]
      init(_ segments: [TranscriptMarkdown.Segment]) { self.segments = segments }
    }

    init() { cache.countLimit = 4_000 }

    func segments(_ chunk: String, settled: Bool) -> [TranscriptMarkdown.Segment] {
      if settled, let box = cache.object(forKey: chunk as NSString) { return box.segments }
      let segments = TranscriptMarkdown.segments(chunk, style: style)
      if settled { cache.setObject(Box(segments), forKey: chunk as NSString) }
      return segments
    }

    func chunks(_ markdown: String) -> [String] {
      let bytes = Array(markdown.utf8)
      var start = 0
      return StreamMarkdown.stableChunks(bytes).map { length in
        defer { start += length }
        return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
      }
    }
  }

  final class TranscriptCell: UICollectionViewListCell {
    private let stack = UIStackView()
    /// The paced part's chunk views, by part index.
    private var chunkViews: [ChunkView] = []
    private var pacedPart: Int?

    override init(frame: CGRect) {
      super.init(frame: frame)
      stack.axis = .vertical
      stack.spacing = 8
      stack.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(stack)
      let guide = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: guide.topAnchor),
        stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
      ])
      backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ row: TranscriptRow, renderer: ChunkRenderer, pace: LivePace?) {
      stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
      chunkViews = []
      pacedPart = nil
      if let header = row.header {
        stack.addArrangedSubview(Self.label(header.isEmpty ? "Unknown model" : header, .footnote, .secondaryLabel))
      }
      for (index, part) in row.parts.enumerated() {
        switch part {
        case .plain(let text):
          let label = Self.label(text, .body, .label)
          label.textAlignment = .natural
          let bubble = UIView()
          bubble.backgroundColor = .secondarySystemBackground
          bubble.layer.cornerRadius = 14
          label.translatesAutoresizingMaskIntoConstraints = false
          bubble.addSubview(label)
          NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
          ])
          stack.addArrangedSubview(bubble)
        case .note(let text):
          stack.addArrangedSubview(Self.label("[\(text)]", .caption1, .tertiaryLabel))
        case .markdown(let text):
          if let pace, pace.part == index {
            pacedPart = index
            let chunks = pace.chunks()
            for (k, chunk) in chunks.enumerated() {
              let view = ChunkView()
              view.show(renderer.segments(chunk, settled: k < chunks.count - 1))
              chunkViews.append(view)
              stack.addArrangedSubview(view)
            }
          } else {
            for chunk in renderer.chunks(text) {
              let view = ChunkView()
              view.show(renderer.segments(chunk, settled: !row.live))
              stack.addArrangedSubview(view)
            }
          }
        }
      }
      if row.ownsBar {
        stack.addArrangedSubview(
          Self.label("[Copy · Regenerate · versions: not in M1]", .caption1, .tertiaryLabel))
      }
    }

    /// The paced part grew: chunks before `from` are as they were; the one
    /// at `from` (now settled, or still growing) and any after it are drawn.
    func showPaced(_ change: LivePace.Change, renderer: ChunkRenderer) {
      guard pacedPart == change.part else { return }
      let insertAfter = chunkViews.last ?? stack.arrangedSubviews.last
      var position = insertAfter.flatMap { stack.arrangedSubviews.firstIndex(of: $0) }.map { $0 + 1 }
        ?? stack.arrangedSubviews.count
      for k in max(0, change.from)..<change.chunks.count {
        let settled = k < change.chunks.count - 1
        if k < chunkViews.count {
          chunkViews[k].show(renderer.segments(change.chunks[k], settled: settled))
        } else {
          let view = ChunkView()
          view.show(renderer.segments(change.chunks[k], settled: settled))
          chunkViews.append(view)
          stack.insertArrangedSubview(view, at: position)
          position += 1
        }
      }
    }

    static func label(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor) -> UILabel {
      let label = UILabel()
      label.text = text
      label.font = .preferredFont(forTextStyle: style)
      label.adjustsFontForContentSizeCategory = true
      label.textColor = color
      label.numberOfLines = 0
      return label
    }
  }

  /// One chunk: its text segments in TextKit 2 text views, its code and
  /// tables in boxes that scroll sideways. A chunk shown again with the same
  /// kinds of segments keeps its views and only sets their text.
  final class ChunkView: UIStackView {
    private var kinds: [Int] = []

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      spacing = 8
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ segments: [TranscriptMarkdown.Segment]) {
      let next = segments.map(Self.kind)
      if next != kinds {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        for kind in next { addArrangedSubview(kind == 0 ? Self.textView() : CodeBox()) }
        kinds = next
      }
      for (view, segment) in zip(arrangedSubviews, segments) {
        switch segment {
        case .text(let text):
          if let textView = view as? UITextView, textView.attributedText != text {
            textView.attributedText = text
          }
        case .code(let language, let code):
          (view as? CodeBox)?.show(title: language ?? "code", text: code)
        case .table(let rows):
          (view as? CodeBox)?.show(title: "table (grid not in M1)", text: Self.grid(rows))
        }
      }
    }

    static func kind(_ segment: TranscriptMarkdown.Segment) -> Int {
      if case .text = segment { return 0 }
      return 1
    }

    static func textView() -> UITextView {
      let view = UITextView(usingTextLayoutManager: true)
      view.isEditable = false
      view.isScrollEnabled = false
      view.backgroundColor = .clear
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.setContentCompressionResistancePriority(.required, for: .vertical)
      return view
    }

    static func grid(_ rows: [[String]]) -> String {
      let columns = rows.map(\.count).max() ?? 0
      let widths = (0..<columns).map { c in rows.map { c < $0.count ? $0[c].count : 0 }.max() ?? 0 }
      return rows.map { row in
        (0..<columns).map { c in
          let cell = c < row.count ? row[c] : ""
          return cell + String(repeating: " ", count: widths[c] - cell.count)
        }.joined(separator: "  ")
      }.joined(separator: "\n")
    }
  }

  /// Code or a table: a monospace block that scrolls sideways, under a
  /// one-line title.
  final class CodeBox: UIView {
    private let title = TranscriptCell.label("", .caption2, .secondaryLabel)
    private let scroll = UIScrollView()
    private let body = UILabel()

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .secondarySystemBackground
      layer.cornerRadius = 10
      body.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
      body.numberOfLines = 0
      body.lineBreakMode = .byClipping
      scroll.showsHorizontalScrollIndicator = true
      scroll.alwaysBounceVertical = false
      for view in [title, scroll, body] { view.translatesAutoresizingMaskIntoConstraints = false }
      addSubview(title)
      addSubview(scroll)
      scroll.addSubview(body)
      NSLayoutConstraint.activate([
        title.topAnchor.constraint(equalTo: topAnchor, constant: 6),
        title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
        title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
        scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        body.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        body.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        body.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 10),
        body.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -10),
        scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: body.heightAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(title: String, text: String) {
      if self.title.text != title { self.title.text = title }
      if body.text != text { body.text = text }
    }
  }
#endif
