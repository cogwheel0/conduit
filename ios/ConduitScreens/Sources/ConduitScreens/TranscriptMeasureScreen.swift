#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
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
    private let readoutBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private var traffic = AnswerTraffic()
    /// The screen has been popped or dismissed.
    private var gone = false
    private let renderer = ChunkRenderer()
    /// The rows as last told, by id, and the items the list shows: each
    /// row's pieces, every stable chunk its own item (`TranscriptItems`).
    private var rows: [String: TranscriptRow] = [:]
    private var items: [String: TranscriptItem] = [:]
    private var rowItems: [String: [String]] = [:]
    /// Settled parts' chunks, by their text.
    private var chunkCache: [String: [String]] = [:]
    private var paces: [String: LivePace] = [:]
    /// Keeps the trailing edge in view while an answer grows.
    private var following = true
    private let monitorWasRunning = MeasureMonitor.shared.isRunning

    // Measuring.
    private var started = CACurrentMediaTime()
    private var steps: [String: Double] = [:]
    private var firstRowsLogged = false
    private var topLogged = false
    /// The monitor's counts when this screen opened: the readout's "since
    /// open" leaves out what came before (Flutter's page, another screen).
    private var openedWith: [FrameCounter.Phase: FrameCounter.Tally] = [:]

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
      monitor.extra = { TextViewCensus.line() }
      monitor.start()
      openedWith = monitor.counter.totals
      started = CACurrentMediaTime()
      Task { await model.start() }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
      // A footprint sample still waiting belongs to this screen's moments:
      // once it has gone, a late one would be mislabelled.
      gone = true
      let monitor = MeasureMonitor.shared
      monitor.logTotals()
      monitor.phase = { .away }
      monitor.onFrame = nil
      monitor.onSecond = nil
      monitor.extra = { "" }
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
      let registration = UICollectionView.CellRegistration<TranscriptItemCell, String> {
        [weak self] cell, _, id in
        guard let self, let item = self.items[id] else { return }
        cell.show(item, renderer: self.renderer)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
      }
    }

    private func setUpReadout() {
      readout.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
      // A second with several phases has a line for each.
      readout.numberOfLines = 0
      readout.text = "starting"
      let bar = readoutBar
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
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      // The readout grows with its lines: the list starts under it.
      let height = readoutBar.frame.height
      if collectionView.contentInset.top != height { collectionView.contentInset.top = height }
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
      var total = [0, 0, 0]
      for (phase, tally) in MeasureMonitor.shared.counter.totals {
        for k in 0..<3 { total[k] += tally.over[k] - (openedWith[phase]?.over[k] ?? 0) }
      }
      return "\(status), following \(following)\n\(tick.replacingOccurrences(of: "tick ", with: ""))\n"
        + "since open over24/33/50 \(total[0])/\(total[1])/\(total[2])"
    }

    private func rowsChanged() {
      let interval = signposter.beginInterval("transcript.apply", id: signposter.makeSignpostID())
      defer { signposter.endInterval("transcript.apply", interval) }
      var next: [String: TranscriptRow] = [:]
      for row in model.rows {
        next[row.id] = row
        if row.live, paces[row.id] == nil { paces[row.id] = LivePace(row: row, now: CACurrentMediaTime()) }
      }
      for id in paces.keys where next[id]?.live != true { paces[id] = nil }
      rows = next
      let first = !firstRowsLogged && !model.rows.isEmpty
      applyItems { [weak self] in
        guard let self, first else { return }
        self.firstRowsLogged = true
        self.collectionView.layoutIfNeeded()
        self.scrollToEnd()
        self.collectionView.layoutIfNeeded()
        let now = CACurrentMediaTime()
        MeasureMonitor.log(
          String(
            format: "first-row ms=%.0f open=%.0f subscribe=%.0f get=%.0f rows=%d items=%d",
            (now - self.started) * 1000, (self.steps["opened"] ?? 0) * 1000,
            (self.steps["subscribed"] ?? 0) * 1000, (self.steps["fetched"] ?? 0) * 1000,
            self.model.rows.count, self.items.count))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
          guard let self, !self.gone else { return }
          MeasureMonitor.log(MeasureMonitor.footprintLine("open"))
        }
      }
    }

    private func chunked(_ text: String) -> [String] {
      if let cached = chunkCache[text] { return cached }
      if chunkCache.count > 8_000 { chunkCache = [:] }
      let chunks = TranscriptItems.chunks(text)
      chunkCache[text] = chunks
      return chunks
    }

    /// Every row's items again; only items whose content changed are
    /// configured again.
    private func applyItems(completion: (() -> Void)? = nil) {
      let built = TranscriptItems.items(model.rows, paced: paces, chunker: chunked)
      var next: [String: TranscriptItem] = [:]
      var byRow: [String: [String]] = [:]
      var changed: [String] = []
      for item in built {
        next[item.id] = item
        byRow[item.row, default: []].append(item.id)
        if let old = items[item.id], old != item { changed.append(item.id) }
      }
      items = next
      rowItems = byRow
      var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
      snapshot.appendSections([0])
      snapshot.appendItems(built.map(\.id))
      snapshot.reconfigureItems(changed)
      dataSource.apply(snapshot, animatingDifferences: false, completion: completion)
    }

    private func liveChanged(_ id: String) {
      guard let row = model.rows.first(where: { $0.id == id }) else { return }
      let old = rows[id]
      rows[id] = row
      if paces[id] == nil { paces[id] = LivePace(row: row, now: CACurrentMediaTime()) }
      // Only a change outside the paced text's growth (a block came or
      // went, a part rewritten) builds the items again; the paced text
      // grows on the display link.
      if LivePace.needsRebuild(old: old, new: row, pace: paces[id]) {
        paces[id]?.restart(row: row, now: CACurrentMediaTime())
        applyItems()
      }
    }

    /// Each display frame: every live answer's paced text moves on. Its last
    /// chunk item is drawn again in place, and a chunk that begins is
    /// inserted after it: no other item is touched.
    private func tick(_ now: Double) {
      guard !paces.isEmpty else { return }
      let interval = signposter.beginInterval("transcript.tick", id: signposter.makeSignpostID())
      defer { signposter.endInterval("transcript.tick", interval) }
      for (id, var pace) in paces {
        let done = model.live[id]?.ended ?? true
        let change = pace.step(row: rows[id], done: done, now: now)
        paces[id] = pace
        guard let change, let row = rows[id] else { continue }
        updateLive(row, change)
      }
    }

    /// The paced part's chunks from `change.from` on: the one that grew is
    /// drawn again in place (if in view), and new ones are inserted after
    /// it. Chunks before `from` are not looked at.
    private func updateLive(_ row: TranscriptRow, _ change: LivePace.Change) {
      var added: [String] = []
      for (offset, text) in change.chunks.enumerated() {
        let k = change.from + offset
        let item = TranscriptItem(
          id: TranscriptItems.chunkId(row.id, part: change.part, chunk: k), row: row.id,
          content: .chunk(text, settled: k < change.count - 1))
        guard let previous = items[item.id] else {
          added.append(item.id)
          items[item.id] = item
          continue
        }
        guard previous != item else { continue }
        items[item.id] = item
        if let path = dataSource.indexPath(for: item.id),
          let cell = collectionView.cellForItem(at: path) as? TranscriptItemCell
        {
          cell.show(item, renderer: renderer)
        }
      }
      guard !added.isEmpty else { return }
      let old = rowItems[row.id] ?? []
      rowItems[row.id] = old + added
      let prefix = "\(row.id)/p\(change.part)/c"
      var snapshot = dataSource.snapshot()
      guard let after = old.last(where: { $0.hasPrefix(prefix) && snapshot.indexOfItem($0) != nil })
      else {
        applyItems()
        return
      }
      snapshot.insertItems(added, afterItem: after)
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    // MARK: Cells in and out of view

    func collectionView(
      _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      // A cell prepared earlier may show an item that has changed since, or
      // have let go of its drawing.
      guard let cell = cell as? TranscriptItemCell, let id = dataSource.itemIdentifier(for: indexPath),
        let item = items[id], cell.item != item || cell.released
      else { return }
      cell.show(item, renderer: renderer)
    }

    func collectionView(
      _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      // Out of view a cell keeps no text, so no drawing: only what is in
      // view, and what UIKit prepares near it, holds pixels.
      (cell as? TranscriptItemCell)?.release()
    }

    private func milestone(_ milestone: TranscriptModel.Milestone) {
      let since = CACurrentMediaTime() - started
      switch milestone {
      case .opened: steps["opened"] = since
      case .subscribed: steps["subscribed"] = since
      case .reading(let reasons): MeasureMonitor.log("get reason=\(reasons.joined(separator: "+"))")
      case .fetched(let messages):
        if steps["fetched"] == nil { steps["fetched"] = since }
        MeasureMonitor.log("get messages=\(messages)")
      case .started(let id):
        following = true
        traffic.started(id, counts: meter?.messageCounts(id) ?? [:])
      case .ended(let id):
        // This run of this answer: its own frames, apart from any other
        // answer streaming beside it and from an earlier run under its id.
        // The span is the frames after its `turn.started` up to and with its
        // end (`turn.completed` or `turn.failed`): neither `turn.started`
        // nor the `turn.finished` after the end is in it. No run began (an
        // end replayed with no start): nothing to report.
        guard let counts = traffic.ended(id, counts: meter?.messageCounts(id) ?? [:]) else { return }
        let all = counts.values.reduce(into: WireMeter.Count()) { sum, count in
          sum.frames += count.frames
          sum.bytes += count.bytes
        }
        let delta = counts[EventNames.turnDelta] ?? .init()
        let blocks = counts[EventNames.turnBlocks] ?? .init()
        let chars = model.live[id]?.finalText?.utf16.count ?? 0
        MeasureMonitor.log(
          "answer span=after-start-to-end bytes=\(all.bytes) frames=\(all.frames) deltaBytes=\(delta.bytes) deltaFrames=\(delta.frames) blocksBytes=\(blocks.bytes) blocksFrames=\(blocks.frames) chars=\(chars)"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
          guard let self, !self.gone else { return }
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
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
        guard let self, !self.gone else { return }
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
    /// After each layout pass, before the end is kept.
    var onLayout: (() -> Void)?

    var bottomOffset: CGFloat {
      max(
        -adjustedContentInset.top,
        contentSize.height - bounds.height + adjustedContentInset.bottom)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      onLayout?()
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

  // MARK: Rows

  /// Renders chunks of markdown into segments, keeping settled chunks' by
  /// their text.
  @MainActor
  final class ChunkRenderer {
    let style = TranscriptMarkdown.Style.standard
    private let cache = NSCache<NSString, Box>()
    /// The heights settled chunks measured at, in this renderer's style.
    var sizes = ChunkSizes()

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
  }

  /// One item: a question bubble, a model header, a chunk, a note or the bar.
  final class TranscriptItemCell: UICollectionViewListCell {
    private(set) var item: TranscriptItem?
    /// Let go of its text when it left the display.
    private(set) var released = false
    private var body: UIView?
    private var chunk: ChunkView?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ item: TranscriptItem, renderer: ChunkRenderer) {
      released = false
      self.item = item
      var top: CGFloat = 2
      switch item.content {
      case .chunk(let text, let settled):
        let view = chunk ?? ChunkView()
        chunk = view
        install(view)
        view.show(renderer.segments(text, settled: settled))
      case .question(let text):
        top = 14
        install(Self.bubble(text))
      case .header(let name):
        top = 12
        install(Self.label(name.isEmpty ? "Unknown model" : name, .footnote, .secondaryLabel))
      case .bar:
        install(Self.label("[Copy · Regenerate · versions: not in M1]", .caption1, .tertiaryLabel))
      case .block(let block, _), .blockBody(let block):
        install(Self.label("[\(block.kind.rawValue) (not drawn in M1)]", .caption1, .tertiaryLabel))
      case .questionFiles, .held, .notSent, .aside, .thinking, .followUps:
        install(Self.label("[not drawn in M1]", .caption1, .tertiaryLabel))
      }
      contentView.directionalLayoutMargins = NSDirectionalEdgeInsets(
        top: top, leading: 16, bottom: 2, trailing: 16)
    }

    func release() {
      chunk?.release()
      released = true
    }

    private func install(_ view: UIView) {
      guard body !== view else { return }
      body?.removeFromSuperview()
      body = view
      view.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(view)
      let guide = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: guide.topAnchor),
        view.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
      ])
    }

    static func bubble(_ text: String) -> UIView {
      let label = label(text, .body, .label)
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
      return bubble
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

  /// The text views the measuring transcript has made, for the readout:
  /// how many are alive, how many are in a window, and the backing their
  /// area in a window would take (width × height × scale² × 4 bytes).
  @MainActor
  enum TextViewCensus {
    static let all = NSHashTable<UITextView>.weakObjects()

    static func line() -> String {
      var alive = 0
      var inWindow = 0
      var bytes = 0.0
      for view in all.allObjects {
        alive += 1
        guard view.window != nil, view.attributedText.length > 0 else { continue }
        inWindow += 1
        let scale = view.traitCollection.displayScale
        bytes += Double(view.bounds.width * view.bounds.height * scale * scale) * 4
      }
      return String(format: "tv=%d inWindow=%d backingMB=%.1f", alive, inWindow, bytes / 1_048_576)
    }
  }

  /// What a chunk shown on the chat page needs beyond its text: its words,
  /// where a tapped link goes, and the way to the standard page. The
  /// measuring transcript shows chunks without one.
  @MainActor
  struct ChunkContext {
    var strings: ConduitStrings
    /// A link tapped in the text; true when it was handled.
    var openLink: (URL) -> Bool
    var stepAside: () -> Void
  }

  /// One chunk: its text segments in TextKit 2 text views, its code and
  /// tables in boxes that scroll sideways. A chunk of another shape reuses
  /// the views it has of each kind (`SegmentViews`) and makes only what it
  /// lacks.
  final class ChunkView: UIStackView, UITextViewDelegate {
    private var kinds: [Int] = []
    private var released = false
    /// Views a smaller chunk left over: empty, hidden, out of the stack.
    private var spares: [UIView] = []
    static let maxSpares = 6
    var context: ChunkContext?

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      spacing = 8
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ segments: [TranscriptMarkdown.Segment]) {
      let next = segments.map(Self.kind)
      if next != kinds { arrange(next) }
      released = false
      for (view, segment) in zip(arrangedSubviews, segments) {
        switch segment {
        case .text(let text):
          if let textView = view as? UITextView, textView.attributedText != text {
            textView.attributedText = text
          }
        case .code(let language, let code):
          guard let box = view as? CodeBox else { continue }
          guard let context else {
            box.show(title: language ?? "code", text: code)
            continue
          }
          let diagram = language?.lowercased() == "mermaid"
          box.show(
            title: diagram ? context.strings.nativeChatPageDiagram : language ?? context.strings.code,
            text: code, copy: context.strings.copy,
            aside: diagram ? context.strings.nativeChatPageStepAside : nil,
            onAside: context.stepAside)
        case .table(let rows):
          guard let box = view as? CodeBox else { continue }
          if context == nil {
            box.show(title: "table (grid not in M1)", text: Self.grid(rows))
          } else {
            box.show(title: nil, text: Self.grid(rows))
          }
        case .math(let formula):
          guard let box = view as? CodeBox else { continue }
          let strings = context?.strings
          box.show(
            title: strings?.nativeChatPageFormula ?? "formula", text: formula, copy: strings?.copy,
            aside: strings?.nativeChatPageStepAside, onAside: context?.stepAside)
        }
      }
    }

    /// Lets go of every text, so nothing of it stays drawn; `show` sets it
    /// again.
    func release() {
      guard !released else { return }
      released = true
      arrangedSubviews.forEach(Self.empty)
    }

    /// The views for `next` in order, kept where they are when they are
    /// already, without leaving the window.
    private func arrange(_ next: [Int]) {
      let have = arrangedSubviews + spares
      let plan = SegmentViews.plan(have: have.map(Self.kind(of:)), next: next)
      let wanted = zip(next, plan.take).map { kind, index in index.map { have[$0] } ?? make(kind) }
      for view in arrangedSubviews where !wanted.contains(where: { $0 === view }) {
        removeArrangedSubview(view)
      }
      for (index, view) in wanted.enumerated() {
        view.isHidden = false
        if index < arrangedSubviews.count, arrangedSubviews[index] === view { continue }
        removeArrangedSubview(view)
        insertArrangedSubview(view, at: index)
      }
      let left = plan.left.map { have[$0] }
      spares = Array(left.prefix(Self.maxSpares))
      for view in spares {
        view.isHidden = true
        Self.empty(view)
      }
      for view in left.dropFirst(Self.maxSpares) { view.removeFromSuperview() }
      kinds = next
    }

    private func make(_ kind: Int) -> UIView {
      guard kind == 0 else { return CodeBox() }
      let textView = Self.textView()
      textView.delegate = self
      return textView
    }

    private static func kind(of view: UIView) -> Int { view is UITextView ? 0 : 1 }

    private static func empty(_ view: UIView) {
      if let textView = view as? UITextView, textView.attributedText.length > 0 {
        textView.attributedText = NSAttributedString()
      }
      (view as? CodeBox)?.show(title: "", text: "")
    }

    /// Whether a code, table or formula box is among its pieces.
    var hasBoxes: Bool { arrangedSubviews.contains { $0 is CodeBox } }

    /// Its prose is said by the message it belongs to: hidden from
    /// VoiceOver. Its boxes say only their buttons.
    func hideProse() {
      for view in arrangedSubviews {
        if let box = view as? CodeBox {
          box.speaksBody = false
        } else {
          view.accessibilityElementsHidden = true
        }
      }
    }

    /// When the chunk speaks for its message but holds boxes, the message's
    /// words and actions sit on an element over its first text, before the
    /// boxes; nil takes it away.
    func speak(_ message: (words: () -> String, actions: () -> [UIAccessibilityCustomAction], header: Bool)?) {
      guard let message, let first = arrangedSubviews.first else {
        accessibilityElements = nil
        return
      }
      let element = MessageElement(accessibilityContainer: self)
      element.words = message.words
      element.actions = message.actions
      element.accessibilityTraits = message.header ? .header : .staticText
      element.frameView = first
      var elements: [Any] = [element]
      for case let box as CodeBox in arrangedSubviews { elements.append(box) }
      accessibilityElements = elements
    }

    /// Every text of the chunk, for VoiceOver and the whole-answer sheet.
    static func plainText(_ segments: [TranscriptMarkdown.Segment]) -> String {
      TranscriptMarkdown.plainText(segments)
    }

    // A tapped link goes to the page, which opens only what the app's rule
    // allows; without a page nothing opens. iOS 17 asks for an action.
    @available(iOS 17.0, *)
    func textView(
      _ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction
    ) -> UIAction? {
      guard case .link(let url) = textItem.content else { return nil }
      return UIAction { [weak self] _ in _ = self?.context?.openLink(url) }
    }

    /// No long-press menu on a link: its Open would go round the app's rule.
    @available(iOS 17.0, *)
    func textView(
      _ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu
    ) -> UITextItem.MenuConfiguration? {
      guard case .link = textItem.content else { return .init(menu: defaultMenu) }
      return nil
    }

    func textView(
      _ textView: UITextView, shouldInteractWith url: URL, in range: NSRange,
      interaction: UITextItemInteraction
    ) -> Bool {
      if interaction == .invokeDefaultAction { _ = context?.openLink(url) }
      return false
    }

    static func kind(_ segment: TranscriptMarkdown.Segment) -> Int {
      if case .text = segment { return 0 }
      return 1
    }

    static func textView() -> UITextView {
      let view = UITextView(usingTextLayoutManager: true)
      view.isEditable = false
      view.isScrollEnabled = false
      view.scrollsToTop = false
      view.backgroundColor = .clear
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.adjustsFontForContentSizeCategory = false
      // Links in the system's link colour, whatever tint the page sets for
      // its bar (T3 Code colours them; it does not underline them).
      view.linkTextAttributes = [.foregroundColor: UIColor.link]
      view.setContentCompressionResistancePriority(.required, for: .vertical)
      TextViewCensus.all.add(view)
      return view
    }

    static func grid(_ rows: [[String]]) -> String { TranscriptMarkdown.grid(rows) }
  }

  /// Code or a table: a monospace block that scrolls sideways, under a
  /// one-line header: its title on the leading side and, when given, a way
  /// to the standard page and Copy on the trailing side.
  final class CodeBox: UIView {
    private let title = TranscriptItemCell.label("", .caption2, .secondaryLabel)
    private let asideButton = UIButton(type: .system)
    private let copyButton = UIButton(type: .system)
    private let header = UIStackView()
    private let scroll = UIScrollView()
    private let body = UILabel()
    private var onAside: (() -> Void)?
    private var copied = false
    /// Whether VoiceOver hears its title and text, or only its buttons
    /// (inside an answer, whose words the message says).
    var speaksBody = true {
      didSet {
        title.accessibilityElementsHidden = !speaksBody
        scroll.accessibilityElementsHidden = !speaksBody
      }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .secondarySystemBackground
      layer.cornerRadius = 8
      layer.cornerCurve = .continuous
      layer.borderWidth = 1 / UIScreen.main.scale
      layer.borderColor = UIColor.separator.cgColor
      body.font = UIFontMetrics(forTextStyle: .body).scaledFont(
        for: .monospacedSystemFont(ofSize: 13, weight: .regular))
      body.adjustsFontForContentSizeCategory = true
      body.numberOfLines = 0
      body.lineBreakMode = .byClipping
      scroll.showsHorizontalScrollIndicator = true
      scroll.alwaysBounceVertical = false
      // The transcript alone answers a tap on the status bar.
      scroll.scrollsToTop = false
      title.alpha = 0.6
      // Small, at the trailing edge: Copy keeps its own size, the title
      // keeps its words, and the way to the standard page truncates first.
      // Both stop growing at a size the header holds whole.
      for button in [asideButton, copyButton] {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
          textStyle: .caption1)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
          [weak button] in
          var attributes = $0
          attributes.font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: button?.traitCollection)
          return attributes
        }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        // One line: a title that may wrap keeps the narrowest width it was
        // ever laid out at, and a box reused for another answer showed one
        // letter of it.
        configuration.titleLineBreakMode = .byTruncatingTail
        button.configuration = configuration
        button.maximumContentSizeCategory = .accessibilityMedium
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        button.isHidden = true
      }
      asideButton.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
      asideButton.addAction(UIAction { [weak self] _ in self?.onAside?() }, for: .primaryActionTriggered)
      copyButton.addAction(UIAction { [weak self] _ in self?.copy() }, for: .primaryActionTriggered)
      header.axis = .horizontal
      header.spacing = 12
      header.alignment = .center
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
      title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      for view in [title, asideButton, copyButton] { header.addArrangedSubview(view) }
      for view in [header, scroll, body] { view.translatesAutoresizingMaskIntoConstraints = false }
      addSubview(header)
      addSubview(scroll)
      scroll.addSubview(body)
      NSLayoutConstraint.activate([
        header.topAnchor.constraint(equalTo: topAnchor, constant: 4),
        header.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
        header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
        scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        body.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        body.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        body.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
        body.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
        scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: body.heightAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      asideButton.setNeedsUpdateConfiguration()
      copyButton.setNeedsUpdateConfiguration()
    }

    /// Each button answers within 44 points of its middle, though the
    /// header draws it smaller.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
      for button in [copyButton, asideButton] where !button.isHidden && button.isEnabled {
        let frame = button.convert(button.bounds, to: self)
        let target = frame.insetBy(dx: min(0, (frame.width - 44) / 2), dy: min(0, (frame.height - 44) / 2))
        if target.contains(point) { return button }
      }
      return super.hitTest(point, with: event)
    }

    /// `title` nil leaves the header empty; `copy` and `aside` name its
    /// buttons, which show only when named.
    func show(
      title: String?, text: String, copy: String? = nil, aside: String? = nil,
      onAside: (() -> Void)? = nil
    ) {
      if self.title.text != title { self.title.text = title }
      if body.text != text { body.text = text }
      self.onAside = onAside
      asideButton.isHidden = aside == nil
      if asideButton.configuration?.title != aside {
        asideButton.configuration?.title = aside
        asideButton.invalidateIntrinsicContentSize()
      }
      copyButton.isHidden = copy == nil
      copied = false
      copyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
      copyButton.accessibilityLabel = copy
      body.accessibilityLabel = [title, text].compactMap { $0 }.joined(separator: ", ")
    }

    private func copy() {
      UIPasteboard.general.string = body.text
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      copyButton.configuration?.image = UIImage(systemName: "checkmark")
      copied = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
        guard let self, self.copied else { return }
        self.copied = false
        self.copyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
      }
    }
  }

  /// A message's one VoiceOver element over its first text, when its chunk
  /// also holds boxes whose buttons stay their own elements.
  final class MessageElement: UIAccessibilityElement {
    var words: (() -> String)?
    var actions: (() -> [UIAccessibilityCustomAction])?
    weak var frameView: UIView?

    override var accessibilityLabel: String? {
      get { words?() }
      set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get { actions?() }
      set {}
    }

    override var accessibilityFrame: CGRect {
      get {
        guard let view = frameView else { return .zero }
        return UIAccessibility.convertToScreenCoordinates(view.bounds, in: view)
      }
      set {}
    }
  }
#endif
