#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import SafariServices
  import UIKit
  import os

  /// The native chat page's transcript: the app's open chat read through a
  /// `TranscriptModel`, drawn as M1's candidate 1 (a list whose item is one
  /// stable chunk of an answer, or one piece of a row), with the look the
  /// design note sets out (`t1a/design.md`): the question in a bubble on the
  /// trailing side, the answer as plain full-width text, one-line rows for
  /// reasoning, tools and status that open in place, and the action row
  /// under a finished answer. What it does not draw is named in a row that
  /// steps aside to the standard chat page.
  @MainActor
  final class ChatTranscriptController: UIViewController, UICollectionViewDelegate,
    UICollectionViewDataSourcePrefetching
  {
    var handOff: ((NativeChatPageController.HandOff) -> Void)?
    /// A follow-up tapped: sent as the page's composer sends.
    var onFollowUp: ((String) -> Void)?
    /// A tap on the list: the composer lets go of the keyboard.
    var onTapList: (() -> Void)?
    /// Edit on a question: its id and words, for the composer.
    var onEdit: ((String, String) -> Void)?
    /// An opened report's Thread: its sub-agent's chat, the row at the top
    /// of the list now and the rows open, as Back brings them back ([landAt]).
    var onOpenThread: ((String, String?, Set<String>) -> Void)?
    /// A chat that opens with these rows open and lands with this row at the
    /// top, not at its end: the one Back from a Thread goes to.
    var landAt: (chat: String, row: String?, open: Set<String>)?
    /// Retry and Cancel on an answer waiting in the offline queue, and the
    /// page's notices for what they leave to say.
    var queuedActions: QueuedAnswerActions? {
      didSet {
        // Its buttons wait while a call is out, and come back when it ends.
        queuedActions?.onBusy = { [weak self] messageId in
          guard let self else { return }
          self.reconfigure(
            (self.rowItems[messageId] ?? []).filter { if case .queued = self.items[$0]?.content { true } else { false } })
        }
      }
    }
    var say: ((String) -> Void)?
    /// A Compare Models answer's Stop, Merge or Stop Merging, for the page.
    var onCompare: ((CompareAsk) -> Void)?
    /// Whether the page thinks a reply runs, for the refusal log.
    var answering: () -> Bool = { false }
    /// A temporary chat: its answers are regenerated in the standard page
    /// (the services keep its transcript, and refuse to cut it).
    var temporaryChat: () -> Bool = { false }
    /// The directory a Hermes chat runs its tools in, when Hermes said:
    /// changed files inside it are listed by their path from there.
    var workingDirectory: () -> String? = { nil }
    /// Gives a sheet the page's own look (its light or dark, its direction).
    var dressSheet: ((UINavigationController) -> Void)?
    /// The diff sheet open, which closes when another chat shows and follows
    /// the page's look while it is up.
    private(set) weak var diffSheet: UINavigationController?
    /// An embed's page from the core, for the chat and account shown; its
    /// sheet, which closes as the diff sheet does and holds the one web view.
    var embedDocuments: EmbedDocuments?
    private(set) weak var embedSheet: UINavigationController?
    /// A message's files, opened over the list.
    private var filePreviews: ChatFilePreviews?

    private let model: TranscriptModel
    private var strings: ConduitStrings
    /// The bar's Fork, Branch from Here and Undo Last Turn.
    private lazy var historyActions = AnswerHistoryActions(client: model.client) { [weak model] in
      (model?.chatId, model?.conversation ?? -1)
    }
    private var collectionView: TranscriptCollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var renderer = ChunkRenderer()
    /// The page's diagrams, laid out by the core.
    private lazy var diagrams = DiagramScenes(client: model.client)
    /// The page's one formula renderer: its web view goes when the page stops.
    private lazy var formulas = FormulaRenderer()
    private var rows: [String: TranscriptRow] = [:]
    private var items: [String: TranscriptItem] = [:]
    private var rowItems: [String: [String]] = [:]
    /// The item that speaks for each whole message: its first with words.
    private var firstItems: Set<String> = []
    private var chunkCache: [String: [String]] = [:]
    private var paces: [String: LivePace] = [:]
    /// Open blocks, by item id.
    private var open: Set<String> = []
    private var following = true
    /// The list has laid out at its end since the chat opened.
    private var landed = false
    private var landingFallback: DispatchWorkItem?
    /// The conversation the list shows (`TranscriptModel.conversation`):
    /// another one opens at its end. A new chat getting its id is not
    /// another.
    private var shownConversation: Int?
    private var displayLink: CADisplayLink?
    /// Each answer's links, for VoiceOver's actions, by row id and the text
    /// they were read from.
    /// Read again whenever the parts change (blocks can come after the
    /// text that already changed).
    private var linksCache: [String: (parts: [TranscriptRow.Part], links: [(name: String, url: URL)])] = [:]
    private var olderFailed = false
    /// The question sent from the page is held at the list's top, until the
    /// person scrolls.
    private var pinning = false
    /// Layout passes in a row that moved the list to hold it there: a bound,
    /// not a wait, should a layout never settle.
    private var pinPasses = 0
    static let maxPinPasses = 60
    /// While the last question sent from here is the list's last, the list
    /// keeps room under its end for that question to sit at its top.
    private var pinned = false
    private var endSpace: CGFloat = 0
    /// Where the list was before the last send, until the person moves it.
    private var beforeSend: (offset: CGFloat, following: Bool, pinned: Bool, pinning: Bool)?
    /// T3 Code's list top, and the room under the last row.
    static let topGap: CGFloat = 12
    static let bottomGap: CGFloat = 12

    private let status = UIStackView()
    private let statusSpinner = UIActivityIndicatorView(style: .medium)
    private let statusText = UILabel()
    private let statusRetry = UIButton(configuration: .gray())
    private let statusAside = UIButton(configuration: .borderedProminent())
    private let jump = UIButton(type: .system)
    private var jumpShowing = false

    static let olderItem = "older"

    init(model: TranscriptModel, strings: ConduitStrings) {
      self.model = model
      self.strings = strings
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func present(
      _ presented: UIViewController, animated: Bool, completion: (() -> Void)? = nil
    ) {
      recordOpened(presented)
      super.present(presented, animated: animated, completion: completion)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      setUpList()
      setUpStatus()
      setUpJump()
      model.onRows = { [weak self] in self?.rowsChanged() }
      model.onLive = { [weak self] in self?.liveChanged($0) }
      model.onOlderLoading = { [weak self] _ in self?.reconfigure([Self.olderItem]) }
      setUpFiles()
      rowsChanged()
    }

    private func setUpFiles() {
      let files = ChatFiles(client: model.client) { [weak model] in (model?.chatId, model?.conversation ?? -1) }
      files.onChange = { [weak self] in self?.filesChanged() }
      let previews = ChatFilePreviews(files: files, strings: strings)
      previews.host = self
      previews.stepAside = { [weak self] in self?.handOff?(.stepAside) }
      previews.say = { [weak self] in self?.say?($0) }
      filePreviews = previews
    }

    /// A file started or stopped arriving: its chip shows it.
    private func filesChanged() {
      reconfigure(
        items.values.filter { item in
          switch item.content {
          case .questionFiles: true
          case .block(let block, _): block.kind == .files
          default: false
          }
        }.map(\.id))
    }

    func show(strings: ConduitStrings) {
      guard strings.localization != self.strings.localization else { return }
      self.strings = strings
      filePreviews?.strings = strings
      guard isViewLoaded else { return }
      jump.accessibilityLabel = strings.scrollToBottom
      // A box's header holds words of the language: its height may change.
      renderer.sizes = ChunkSizes()
      reconfigureAll()
      showStatus()
    }

    /// The page has gone: no frame runs for it.
    /// Set once the page stops: a late reply asks for no frames.
    private var stopped = false

    func stop() {
      stopped = true
      formulas.drop()
      filePreviews?.leave()
      displayLink?.invalidate()
      displayLink = nil
      landingFallback?.cancel()
    }

    // MARK: List

    private func setUpList() {
      var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
      configuration.showsSeparators = false
      configuration.backgroundColor = .clear
      let layout = TranscriptLayout { _, environment in
        NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
      }
      collectionView = TranscriptCollectionView(frame: view.bounds, collectionViewLayout: layout)
      layout.keepsBottom = { [weak self] in self?.following ?? false }
      collectionView.keepsBottom = { [weak self] in self?.following ?? false }
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.selfSizingInvalidation = .enabledIncludingConstraints
      collectionView.delegate = self
      collectionView.prefetchDataSource = self
      collectionView.alpha = 0
      // The list scrolls under the bar and the toolbar; T3 Code's 12 points
      // under the bar.
      collectionView.contentInset = UIEdgeInsets(
        top: Self.topGap, left: 0, bottom: Self.bottomGap, right: 0)
      collectionView.keyboardDismissMode = .interactive
      collectionView.onLayout = { [weak self] in self?.laidOut() }
      let tap = UITapGestureRecognizer(target: self, action: #selector(tappedList))
      tap.cancelsTouchesInView = false
      collectionView.addGestureRecognizer(tap)
      view.addSubview(collectionView)
      // A cell per kind of view an item is drawn with, so a recycled cell
      // keeps its views rather than swapping one for another.
      var registrations: [String: UICollectionView.CellRegistration<PageItemCell, String>] = [:]
      for kind in TranscriptItem.Content.reuseKinds + [Self.olderItem] {
        registrations[kind] = .init { [weak self] cell, _, id in self?.configure(cell, id) }
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        [weak self] collectionView, indexPath, id in
        let kind = self?.reuseKind(id) ?? Self.olderItem
        return collectionView.dequeueConfiguredReusableCell(
          using: registrations[kind] ?? registrations[Self.olderItem]!, for: indexPath, item: id)
      }
    }

    /// Rows about to show: their settled chunks are parsed and laid out off
    /// the main thread, so the frame that shows one only draws it.
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt paths: [IndexPath]) {
      let width = renderer.width ?? collectionView.bounds.width - 32
      let textSize = ChunkView.textSize(collectionView.traitCollection)
      for path in paths {
        guard let id = dataSource.itemIdentifier(for: path), case .chunk(let text, true)? = items[id]?.content
        else { continue }
        renderer.prepare(text, width: width, textSize: textSize)
      }
    }

    private func reuseKind(_ id: String) -> String {
      id == Self.olderItem ? Self.olderItem : items[id]?.content.reuseKind ?? Self.olderItem
    }

    private func chunked(_ text: String) -> [String] {
      if let cached = chunkCache[text] { return cached }
      if chunkCache.count > 8_000 { chunkCache = [:] }
      let chunks = TranscriptItems.chunks(text)
      chunkCache[text] = chunks
      return chunks
    }

    @objc private func tappedList() { onTapList?() }

    private func rowsChanged() {
      if shownConversation != model.conversation {
        // Another chat: it opens at its end, hidden until it lands there.
        shownConversation = model.conversation
        pinning = false
        pinned = false
        landingFallback?.cancel()
        landingFallback = nil
        landed = false
        following = true
        // Back from a Thread: the rows open when it was tapped, open again.
        open = landAt.flatMap { $0.chat == model.chatId ? $0.open : nil } ?? []
        linksCache = [:]
        olderFailed = false
        collectionView.alpha = 0
        for sheet in [diffSheet, embedSheet] where sheet?.isBeingDismissed == false {
          sheet?.presentingViewController?.dismiss(animated: false)
        }
        filePreviews?.leave()
      }
      var next: [String: TranscriptRow] = [:]
      for row in model.rows {
        next[row.id] = row
        if row.live, paces[row.id] == nil {
          paces[row.id] = LivePace(row: row, now: CACurrentMediaTime())
        } else if row.live, let pace = paces[row.id], pace.replaced(by: row) {
          // A regroup moved the paced text to another part (a merged Hermes
          // status went): start again from it, as `liveChanged` does, or
          // the pace never catches up and the display link never stops.
          paces[row.id]?.restart(row: row, now: CACurrentMediaTime())
        }
        if row.live { paces[row.id]?.wake() }
      }
      for id in paces.keys where next[id]?.live != true { paces[id] = nil }
      rows = next
      runFrames()
      applyItems { [weak self] in self?.land() }
      showStatus()
    }

    /// Whether `id` is a row the list shows.
    func shows(_ id: String) -> Bool { rows[id] != nil }

    /// After the page's own edit: the list follows its end, where the new
    /// answer comes.
    func followEnd() {
      guard isViewLoaded else { return }
      endPin()
      pinned = false
      setEndSpace(0)
      following = true
      collectionView.setNeedsLayout()
    }

    private func applyItems(completion: (() -> Void)? = nil) {
      var built = TranscriptItems.items(model.rows, paced: paces, open: open, chunker: chunked)
      if model.olderRemain {
        built.insert(TranscriptItem(id: Self.olderItem, row: "", content: .thinking), at: 0)
      }
      var next: [String: TranscriptItem] = [:]
      var byRow: [String: [String]] = [:]
      var changed: [String] = []
      // Drawn with another view now: another cell, not the same one again.
      var redrawn: [String] = []
      for item in built {
        next[item.id] = item
        if item.id != Self.olderItem { byRow[item.row, default: []].append(item.id) }
      }
      let first = TranscriptWords.leads(built.filter { $0.id != Self.olderItem })
      for item in built {
        guard let old = items[item.id] else { continue }
        if old.content.reuseKind != item.content.reuseKind {
          redrawn.append(item.id)
        } else if old != item || firstItems.contains(item.id) != first.contains(item.id) {
          changed.append(item.id)
        }
      }
      items = next
      rowItems = byRow
      firstItems = first
      var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
      snapshot.appendSections([0])
      snapshot.appendItems(built.map(\.id))
      snapshot.reconfigureItems(changed.filter { snapshot.indexOfItem($0) != nil })
      snapshot.reloadItems(redrawn.filter { snapshot.indexOfItem($0) != nil })
      dataSource.apply(snapshot, animatingDifferences: false, completion: completion)
    }

    private func reconfigureAll() {
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func liveChanged(_ id: String) {
      guard let row = model.rows.first(where: { $0.id == id }) else { return }
      let old = rows[id]
      rows[id] = row
      // A row showing a stored version is not live: it is not paced.
      guard row.live else {
        paces[id] = nil
        if old != row { applyItems() }
        runFrames()
        return
      }
      if paces[id] == nil { paces[id] = LivePace(row: row, now: CACurrentMediaTime()) }
      paces[id]?.wake()
      if LivePace.needsRebuild(old: old, new: row, pace: paces[id]) {
        paces[id]?.restart(row: row, now: CACurrentMediaTime())
        applyItems()
      } else if old?.finished != row.finished {
        // Finished with its text as it was: its action row comes now.
        applyItems()
      }
      runFrames()
    }

    /// The display link runs only while a live answer's text has more to
    /// show.
    private func runFrames() {
      // A paused answer whose shown text has caught up asks for none until
      // its next frame or its end wakes it.
      let needed = !stopped && paces.values.contains { $0.wantsFrames }
      if needed, displayLink == nil {
        let link = CADisplayLink(target: FrameTarget { [weak self] in self?.tick($0) }, selector: #selector(FrameTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
      } else if !needed, let link = displayLink {
        link.invalidate()
        displayLink = nil
      }
    }

    private func tick(_ now: Double) {
      for (id, var pace) in paces {
        let done = LivePace.done(rows[id])
        let change = pace.step(row: rows[id], done: done, now: now)
        paces[id] = pace
        guard let change, let row = rows[id] else { continue }
        updateLive(row, change)
      }
      runFrames()
    }

    /// M1's rule: the chunk that grew is drawn again in place, new ones are
    /// inserted after it, nothing else is touched.
    private func updateLive(_ row: TranscriptRow, _ change: LivePace.Change) {
      var added: [String] = []
      var resized = false
      for (offset, text) in change.chunks.enumerated() {
        let k = change.from + offset
        let item = TranscriptItem(
          id: TranscriptItems.chunkId(row, part: change.part, chunk: k), row: row.id,
          content: .chunk(
            text,
            settled: TranscriptItems.settled(
              chunk: k, of: change.count, live: true, finished: row.finished, caughtUp: paces[row.id]?.caughtUp)))
        guard let previous = items[item.id] else {
          added.append(item.id)
          items[item.id] = item
          continue
        }
        guard previous != item else { continue }
        items[item.id] = item
        if let path = dataSource.indexPath(for: item.id),
          let cell = collectionView.cellForItem(at: path) as? PageItemCell
        {
          configure(cell, item.id)
          UIView.performWithoutAnimation { resized = cell.resizesForText() || resized }
        }
      }
      // The rows below move in the frame that draws the new line.
      if resized { UIView.performWithoutAnimation { collectionView.layoutIfNeeded() } }
      guard !added.isEmpty else { return }
      let old = rowItems[row.id] ?? []
      let prefix = "\(row.id)/\(row.piece(change.part))/c"
      var snapshot = dataSource.snapshot()
      guard let after = old.last(where: { $0.hasPrefix(prefix) && snapshot.indexOfItem($0) != nil })
      else {
        applyItems()
        return
      }
      rowItems[row.id] = old + added
      snapshot.insertItems(added, afterItem: after)
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    // MARK: Landing and following

    /// Once the chat's rows are in, the list goes to its end in the same
    /// pass and shows; a second later it shows wherever it is.
    private func land() {
      // A new chat lands once its first question, sent from here, shows.
      guard !landed, model.status == .ready || model.status == .newChat,
        !model.rows.isEmpty || model.olderRemain
      else { return }
      if landingFallback == nil {
        let fallback = DispatchWorkItem { [weak self] in self?.reveal() }
        landingFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: fallback)
      }
      // A question sent from here (a new chat's first) is taken to the top
      // by the pin, not to the end; a chat Back returns to, to its row.
      if let target = landAt, target.chat == model.chatId {
        landAt = nil
        if let row = target.row, let first = rowItems[row]?.first, let path = dataSource.indexPath(for: first) {
          collectionView.layoutIfNeeded()
          collectionView.scrollToItem(at: path, at: .top, animated: false)
          following = false
          return reveal()
        }
      }
      if !pinned {
        collectionView.layoutIfNeeded()
        collectionView.contentOffset.y = collectionView.bottomOffset
        collectionView.layoutIfNeeded()
      }
      reveal()
    }

    /// The row at the top of the list as shown.
    private var topRow: String? {
      collectionView.indexPathsForVisibleItems.min().flatMap { dataSource.itemIdentifier(for: $0) }
        .flatMap { items[$0]?.row }
    }

    private func reveal() {
      landingFallback?.cancel()
      landingFallback = nil
      guard !landed else { return }
      landed = true
      showStatus()
      if UIAccessibility.isReduceMotionEnabled {
        collectionView.alpha = 1
      } else {
        UIView.animate(withDuration: 0.2) { self.collectionView.alpha = 1 }
      }
      updateJump()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      following = false
      endPin()
    }

    /// The person, or a scroll made for them, moved the list: the pin holds
    /// no more.
    private func endPin() { (pinning, beforeSend) = (false, nil) }

    // MARK: A turn started here

    /// The page sent a question: once it is laid out it sits at the list's
    /// top, under the bar, and the answer grows below it. The list does not
    /// follow the end meanwhile (the core's rule for a pinned turn).
    func pinSent() {
      beforeSend = (collectionView.contentOffset.y, following, pinned, pinning)
      pinning = true
      pinPasses = 0
      pinned = true
      following = false
    }

    /// The question was refused and left no row: the list is where it was.
    func unpinSent() {
      let before = beforeSend
      pinned = before?.pinned ?? false
      if sentItem == nil { pinned = false }
      if !pinned { setEndSpace(0) }
      guard let before else { return }
      (pinning, following, beforeSend) = (pinned && before.pinning, before.following, nil)
      collectionView.contentOffset.y = min(before.offset, collectionView.bottomOffset)
      collectionView.setNeedsLayout()
    }

    /// The sent question's first item, while it is drawn.
    private var sentItem: String? {
      guard pinned, let id = model.sentQuestionId else { return nil }
      return rowItems[id]?.first
    }

    /// Each layout of the list: the room under the end that lets the sent
    /// question sit at the top, then, once, the question taken there.
    private func laidOut() {
      guard pinned else {
        setEndSpace(0)
        return
      }
      guard let id = sentItem, let path = dataSource.indexPath(for: id),
        let frame = collectionView.layoutAttributesForItem(at: path)?.frame
      else { return }
      let inset = collectionView.adjustedContentInset
      let visible = collectionView.bounds.height - inset.top - (inset.bottom - endSpace)
      setEndSpace(
        CGFloat(PinnedTurn.endSpace(
          visibleHeight: Double(visible),
          // From where the pin puts it: the bubble, under the item's top gap.
          questionTop: Double(frame.minY + PageItemCell.questionGap),
          contentEnd: Double(collectionView.contentSize.height))))
      guard pinning else { return }
      // The bubble's top 12 points under the bar: the item starts its top
      // gap above it. Rows above the question that never showed have
      // estimated heights, so this corrects on every pass until the
      // question's own row is drawn there.
      let correction = PinnedTurn.correction(
        questionTop: Double(frame.minY + PageItemCell.questionGap),
        measured: collectionView.cellForItem(at: path) != nil,
        offset: Double(collectionView.contentOffset.y),
        listTop: Double(collectionView.adjustedContentInset.top),
        maxOffset: Double(collectionView.bottomOffset))
      if let offset = correction.offset {
        // A bound on passes that move the list, should a layout never settle.
        pinPasses += 1
        guard pinPasses < Self.maxPinPasses else { return endPin() }
        collectionView.contentOffset.y = max(CGFloat(offset), -collectionView.adjustedContentInset.top)
        collectionView.setNeedsLayout()
      } else {
        pinPasses = 0
        // There, the pin goes on holding until the person scrolls: the
        // list's end moves under it (the pending question gives way to the
        // stored one, the first words replace the thinking row, the keyboard
        // goes) and UIKit pulls the list back to its end each time. A screen
        // reader's own scrolls are not drags, so it is not held for one.
        if correction.done, UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning {
          pinning = false
        }
      }
      updateJump()
    }

    /// The room the page's floating stack takes at the list's end. While a
    /// sent question is pinned, less of it (the keyboard goes, the state
    /// capsule goes) is given back as room under the end first: UIKit,
    /// seeing the inset shrink, would pull the list back before the next
    /// layout pass restored the room, and the question would dip and return.
    func clear(bottom clearance: CGFloat) {
      guard abs(additionalSafeAreaInsets.bottom - clearance) > 0.5 else { return }
      let less = additionalSafeAreaInsets.bottom - clearance
      if pinned, less > 0 { setEndSpace(endSpace + less) }
      additionalSafeAreaInsets.bottom = clearance
    }

    private func setEndSpace(_ space: CGFloat) {
      guard abs(space - endSpace) > 0.5 else { return }
      endSpace = space
      collectionView.contentInset.bottom = Self.bottomGap + space
    }

    /// Where the person is reading, for the standard page to open there: at
    /// the end, or a message on screen (`ReadingPlace.choose`).
    func readingPlace() -> ReadingPlace? {
      guard isViewLoaded, landed else { return nil }
      let distance = collectionView.bottomOffset - collectionView.contentOffset.y
      let atEnd = following || distance <= CGFloat(JumpToLatest.hideUnder)
      let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let bottom =
        collectionView.contentOffset.y + collectionView.bounds.height
        - collectionView.adjustedContentInset.bottom
      var rows: [ReadingPlace.Row] = []
      var seen = Set<String>()
      for path in collectionView.indexPathsForVisibleItems.sorted() {
        guard let id = dataSource.itemIdentifier(for: path), let item = items[id],
          id != Self.olderItem, !item.row.hasPrefix("sent/"), seen.insert(item.row).inserted,
          let first = rowItems[item.row]?.first, let last = rowItems[item.row]?.last,
          let firstPath = dataSource.indexPath(for: first), let lastPath = dataSource.indexPath(for: last),
          let rowTop = collectionView.layoutAttributesForItem(at: firstPath)?.frame.minY,
          let rowBottom = collectionView.layoutAttributesForItem(at: lastPath)?.frame.maxY,
          let ids = rowItems[item.row]
        else { continue }
        let pieces = ids.compactMap { id -> ReadingPlace.Piece? in
          guard let item = items[id], let path = dataSource.indexPath(for: id),
            let frame = collectionView.layoutAttributesForItem(at: path)?.frame
          else { return nil }
          return ReadingPlace.Piece(
            text: ReadingPlace.weight(item.content), top: Double(frame.minY), bottom: Double(frame.maxY),
            measured: collectionView.cellForItem(at: path) != nil)
        }
        rows.append(
          .init(
            id: item.row, top: Double(rowTop), bottom: Double(rowBottom), pieces: pieces,
            unreleased: unreleased(item.row)))
      }
      return ReadingPlace.choose(
        rows: rows, listTop: Double(top), listBottom: Double(bottom), atEnd: atEnd)
    }

    /// The text a streaming answer has received beyond what its pace has
    /// drawn, in UTF-16 units as `ReadingPlace.weight` counts it.
    private func unreleased(_ rowId: String) -> Int {
      guard let pace = paces[rowId], let part = pace.part, let row = rows[rowId],
        row.parts.indices.contains(part), case .markdown(let received) = row.parts[part]
      else { return 0 }
      let drawn = pace.chunks().reduce(0) { $0 + $1.utf16.count }
      return max(0, received.utf16.count - drawn)
    }

    /// The list, for the page's floating stack to blend its edge into.
    var scrollView: UIScrollView { collectionView }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      // The jump button's scroll, or VoiceOver's.
      endPin()
      settle()
    }

    /// A status-bar tap begins no drag: the list stops following here, or
    /// its layout would hold it at the end.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
      following = false
      endPin()
      return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateJump() }

    /// The page's notice came or went: the end moved.
    override func viewSafeAreaInsetsDidChange() {
      super.viewSafeAreaInsetsDidChange()
      guard isViewLoaded, collectionView != nil else { return }
      collectionView.setNeedsLayout()
      updateJump()
    }

    private func settle() {
      following = collectionView.contentOffset.y >= collectionView.bottomOffset - 40
    }

    private func updateJump() {
      let distance = Double(collectionView.bottomOffset - collectionView.contentOffset.y)
      let shows = landed && JumpToLatest.shows(distanceFromEnd: distance, showing: jumpShowing)
      guard shows != jumpShowing else { return }
      jumpShowing = shows
      let change = { self.jump.alpha = shows ? 1 : 0 }
      if UIAccessibility.isReduceMotionEnabled { change() } else { UIView.animate(withDuration: 0.2, animations: change) }
      jump.isAccessibilityElement = shows
      jump.isUserInteractionEnabled = shows
    }

    private func jumpToLatest() {
      following = true
      endPin()
      UISelectionFeedbackGenerator().selectionChanged()
      let end = CGPoint(x: collectionView.contentOffset.x, y: collectionView.bottomOffset)
      collectionView.setContentOffset(end, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func setUpJump() {
      var configuration = UIButton.Configuration.filled()
      configuration.image = UIImage(systemName: "chevron.down")
      configuration.cornerStyle = .capsule
      configuration.baseBackgroundColor = .secondarySystemBackground
      configuration.baseForegroundColor = .label
      jump.configuration = configuration
      jump.layer.shadowColor = UIColor.black.cgColor
      jump.layer.shadowOpacity = 0.15
      jump.layer.shadowRadius = 8
      jump.layer.shadowOffset = CGSize(width: 0, height: 3)
      jump.alpha = 0
      jump.accessibilityLabel = strings.scrollToBottom
      jump.isAccessibilityElement = false
      jump.isUserInteractionEnabled = false
      jump.addAction(UIAction { [weak self] _ in self?.jumpToLatest() }, for: .primaryActionTriggered)
      jump.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(jump)
      NSLayoutConstraint.activate([
        jump.widthAnchor.constraint(equalToConstant: 44),
        jump.heightAnchor.constraint(equalToConstant: 44),
        jump.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        jump.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
      ])
    }

    // MARK: Loading, failed, new chat

    private func setUpStatus() {
      status.axis = .vertical
      status.alignment = .center
      status.spacing = 12
      statusText.numberOfLines = 0
      statusText.textAlignment = .center
      statusText.font = .preferredFont(forTextStyle: .body)
      statusText.adjustsFontForContentSizeCategory = true
      statusText.textColor = .secondaryLabel
      statusRetry.addAction(
        UIAction { [weak self] _ in Task { await self?.model.retry() } }, for: .primaryActionTriggered)
      statusAside.addAction(
        UIAction { [weak self] _ in self?.handOff?(.stepAside) }, for: .primaryActionTriggered)
      for view in [statusSpinner, statusText, statusRetry, statusAside] as [UIView] {
        status.addArrangedSubview(view)
      }
      status.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(status)
      let margins = view.layoutMarginsGuide
      NSLayoutConstraint.activate([
        status.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        status.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        status.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
      ])
    }

    private func showStatus() {
      statusRetry.configuration?.title = strings.retry
      statusAside.configuration?.title = strings.nativeChatPageStepAside
      var spinning = false
      var text: String?
      var retry = false
      var aside = false
      switch TranscriptOverlay.choose(
        status: model.status, hasRows: !model.rows.isEmpty, landed: landed, olderRemain: model.olderRemain)
      {
      case .loading:
        spinning = true
      case .newChat:
        text = strings.finishDirectSetup
      case .failed:
        text = strings.nativeChatPageLoadFailed
        retry = true
        aside = true
      case .none:
        break
      }
      status.isHidden = !spinning && text == nil
      spinning ? statusSpinner.startAnimating() : statusSpinner.stopAnimating()
      statusSpinner.isHidden = !spinning
      statusText.text = text
      statusText.isHidden = text == nil
      statusRetry.isHidden = !retry
      statusAside.isHidden = !aside
    }

    // MARK: Cells

    private func configure(_ cell: PageItemCell, _ id: String) {
      guard let item = items[id] else { return }
      let row = rows[item.row]
      cell.rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      if id == Self.olderItem {
        cell.showOlder(
          title: olderFailed ? strings.chatShowEarlierFailed : strings.chatShowEarlier,
          loading: model.loadingOlder
        ) { [weak self] in self?.loadOlder() }
        return
      }
      let context = ChunkContext(
        strings: strings,
        openLink: { [weak self] url in self?.openLink(url, row: item.row) ?? false },
        stepAside: { [weak self] in self?.handOff?(.stepAside) }, diagrams: diagrams, formulas: formulas)
      cell.show(
        item, row: row, renderer: renderer, context: context, open: open.contains(id),
        actions: actions(for: item.row))
      // Each item with words of its own is an element, so a message is
      // heard from whatever of it is on screen (`TranscriptWords.spoken`);
      // every one carries its message's actions. Controls stay their own.
      let leads = firstItems.contains(id)
      if let row, Self.speaks(item.content, leads: leads) {
        // Worked out only when VoiceOver asks.
        cell.speak(
          as: { [weak self, weak cell] in
            guard let self, let row = self.rows[item.row], let item = self.items[id] else { return "" }
            return TranscriptWords(self.strings).spoken(
              item, header: row.header, leads: leads, held: row.held, notSent: row.notSent,
              style: self.renderer.style, drawn: { cell?.item?.id == id && cell?.drawn($0) == true }) ?? ""
          },
          header: leads && row.header != nil,
          actions: { [weak self] in self?.rows[row.id].map { self?.accessibilityActions($0) ?? [] } ?? [] })
      } else {
        cell.speakControlsOnly()
      }
    }

    func collectionView(
      _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      guard let cell = cell as? PageItemCell, let id = dataSource.itemIdentifier(for: indexPath),
        let item = items[id], cell.item != item || cell.released
      else { return }
      configure(cell, id)
    }

    func collectionView(
      _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      (cell as? PageItemCell)?.release()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
        || previous?.userInterfaceStyle != traitCollection.userInterfaceStyle
        || previous?.legibilityWeight != traitCollection.legibilityWeight
      else { return }
      // Settled chunks keep their attributed strings by text: made again in
      // the new size, weight or colours.
      renderer = ChunkRenderer()
      reconfigureAll()
    }

    // MARK: Acting

    private func actions(for rowId: String) -> PageItemCell.Actions {
      PageItemCell.Actions(
        toggle: { [weak self] id in self?.toggle(id) },
        stepAside: { [weak self] in self?.handOff?(.stepAside) },
        copy: { [weak self] in self?.copy(rowId) },
        share: { [weak self] view in self?.share(rowId, from: view) },
        selectText: { [weak self] in self?.selectText(rowId) },
        version: { [weak self] step in
          // Another version's blocks share the row's ids: none starts open.
          self?.open = self?.open.filter { !$0.hasPrefix(rowId + "/") } ?? []
          self?.model.showVersion(of: rowId, step: step)
        },
        openSource: { [weak self] url in _ = self?.openAllowed(url) },
        openFile: { [weak self] file in self?.filePreviews?.open(file) },
        fileOpening: { [weak self] file in self?.filePreviews?.isOpening(file) ?? false },
        regenerate: { [weak self] in self?.regenerate(rowId) },
        followUp: { [weak self] text in self?.onFollowUp?(text) },
        questionMenu: { [weak self] in self?.rows[rowId]?.menu ?? [] },
        edit: { [weak self] in self?.edit(rowId) },
        delete: { [weak self] in self?.delete(rowId) },
        readAloud: { [weak self] in self?.readAloud(rowId) },
        stopReadAloud: { [weak self] in self?.handOff?(.stopReadAloud) },
        usage: { [weak self] view in self?.showUsage(rowId, from: view) },
        queued: { [weak self] action in self?.runQueued(action, rowId) },
        queuedBusy: { [weak self] in self?.queuedActions?.isBusy(rowId) ?? false },
        openDiff: { [weak self] files, index in self?.openDiff(files, at: index) },
        workingDirectory: { [weak self] in self?.workingDirectory() },
        openEmbed: { [weak self] embed, tool in self?.openEmbed(embed, tool: tool) },
        openThread: { [weak self] chat in self?.onOpenThread?(chat, self?.topRow, self?.open ?? []) },
        showColumn: { [weak self] answer in
          // Another column's blocks share the row's ids: none starts open.
          self?.open = self?.open.filter { !$0.hasPrefix(rowId + "/") } ?? []
          self?.model.showColumn(of: rowId, answer: answer)
        },
        stopAnswer: { [weak self] answer in self?.onCompare?(.stop(answer)) },
        merge: { [weak self] in self?.onCompare?(.merge(rowId)) },
        stopMerge: { [weak self] in self?.onCompare?(.stopMerge(rowId)) },
        history: { [weak self] action in self?.history(action, rowId) })
    }

    /// The working directory changed: changed files are listed again.
    func workingDirectoryChanged() {
      guard isViewLoaded else { return }
      reconfigure(
        items.values.filter { if case .block(let b, _) = $0.content { b.kind == .changedFiles } else { false } }.map(\.id))
    }

    private func openDiff(_ files: [ChangedFileDto], at index: Int) {
      guard presentedViewController == nil, files.indices.contains(index) else { return }
      let sheet = ChatDiffSheet.presented(
        files: files, index: index, workingDirectory: workingDirectory(), strings: strings)
      dressSheet?(sheet)
      diffSheet = sheet
      present(sheet, animated: true)
    }

    private func openEmbed(_ embed: EmbedDto, tool: Bool) {
      guard presentedViewController == nil else { return }
      let sheet = ChatEmbedSheet.presented(embed: embed, tool: tool, documents: embedDocuments, strings: strings)
      dressSheet?(sheet)
      embedSheet = sheet
      present(sheet, animated: true)
    }

    /// A queued answer's Retry or Cancel. The answer is read again on
    /// `chats.changed`; only what that cannot show is said.
    private func runQueued(_ action: QueuedAnswerAction, _ rowId: String) {
      guard let queuedActions else { return }
      Task { [weak self] in
        let outcome = await queuedActions.run(action, rowId)
        guard let self else { return }
        switch outcome {
        case .effortNotCleared: self.say?(self.strings.reasoningEffortClearIncomplete)
        case .failed: self.say?(self.strings.errorMessage)
        case .done, .ignored: break
        }
      }
    }

    /// Edit on a question: its words go into the composer.
    private func edit(_ rowId: String) {
      guard let row = rows[rowId], row.menu.contains(.edit) else { return }
      onEdit?(rowId, row.text)
    }

    /// Read aloud: the app's speech reads what the answer's bar names.
    private func readAloud(_ rowId: String) {
      guard let ref = model.messageRef(of: rowId) else { return }
      handOff?(.readAloud(messageIds: ref.messageIds, version: ref.version))
    }

    /// Delete, once the person confirms what goes: a question with its
    /// answers, a response whole. What is deleted is what was counted; if
    /// that changed while the confirmation was up, the page asks again.
    private func delete(_ rowId: String) {
      let conversation = model.conversation
      Task { [weak self] in
        guard let self else { return }
        do {
          let target = try self.model.deleteTarget(of: rowId)
          let count = try await self.model.deleteCount(target)
          guard self.model.conversation == conversation, count > 0, self.presentedViewController == nil
          else { return }
          let alert = UIAlertController(
            title: self.strings.deleteMessagesTitle, message: self.strings.deleteMessagesMessage(count: count),
            preferredStyle: .alert)
          alert.addAction(
            UIAlertAction(title: self.strings.delete, style: .destructive) { [weak self] _ in
              self?.confirmedDelete(target, of: rowId, conversation: conversation)
            })
          alert.addAction(UIAlertAction(title: self.strings.cancel, style: .cancel))
          self.present(alert, animated: true)
        } catch {
          self.refused("delete", error, conversation: conversation)
        }
      }
    }

    private func confirmedDelete(_ target: DeleteMessages, of rowId: String, conversation: Int) {
      Task { [weak self] in
        do {
          try await self?.model.delete(target, of: rowId)
        } catch is DeleteTargetChanged {
          guard let self, self.model.conversation == conversation else { return }
          self.delete(rowId)
        } catch {
          self?.refused("delete", error, conversation: conversation)
        }
      }
    }

    /// An action the services refused: logged (codes, never the words), and
    /// said in the words a refused send uses while the same chat shows.
    private func refused(_ action: String, _ error: Error, conversation: Int) {
      PageLog.refused(action, error, answering: answering())
      guard model.conversation == conversation else { return }
      let reason = NotSent(error)
      guard reason != .chatClosed, reason != .stopped, presentedViewController == nil else { return }
      let message =
        switch reason {
        case .replyRunning, .always: TranscriptWords(strings).refusal(reason)
        default: strings.errorMessage
        }
      let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.ok, style: .cancel))
      present(alert, animated: true)
    }

    /// The answer's usage in a popover at the control that asked.
    private func showUsage(_ rowId: String, from source: UIView?) {
      guard let usage = rows[rowId]?.usage, presentedViewController == nil else { return }
      let popover = UsageController(
        title: strings.usageInfoTitle,
        rows: UsageRows.rows(usage, strings: strings),
        note: usage.incomplete ? strings.usageIncomplete : nil)
      popover.modalPresentationStyle = .popover
      if let presentation = popover.popoverPresentationController {
        presentation.sourceView = source ?? view
        if source == nil { presentation.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0) }
        presentation.delegate = popover
      }
      present(popover, animated: true)
    }

    /// The bar's Retry Without Reasoning Effort, Fork, Branch from Here and
    /// Undo Last Turn: none asks first, as on Flutter's bar. A fork or a
    /// branch opens the chat it made; an undo's chat is read again when the
    /// host says it changed.
    private func history(_ action: AnswerAction, _ rowId: String) {
      guard let chatId = model.chatId else { return }
      let actions = historyActions
      let run: () async -> AnswerHistoryActions.Outcome
      switch action {
      case .retryWithoutEffort:
        return regenerate(rowId, withoutReasoningEffort: true)
      case .fork:
        guard let target = model.forkTarget(of: rowId) else { return }
        let openWebUi = model.chatFacts?.abilities.openWebUi == true
        run = { await actions.fork(target, of: chatId, openWebUi: openWebUi) }
      case .hermesBranch: run = { await actions.branch(rowId, of: chatId) }
      case .hermesUndo: run = { await actions.undo(chatId) }
      default: return
      }
      Task { [weak self] in
        let outcome = await run()
        guard let self else { return }
        if let words = AnswerHistoryActions.words(outcome, strings: self.strings) { self.say?(words) }
        switch outcome {
        case .openChat(let id): self.handOff?(.openChat(id))
        case .openSession(let id): self.handOff?(.openHermesSession(id))
        default: break
        }
      }
    }

    /// Regenerate and Retry on a response's bar, as Flutter's do.
    private func regenerate(_ rowId: String, withoutReasoningEffort: Bool = false) {
      guard rows[rowId] != nil else { return }
      if temporaryChat() {
        handOff?(.stepAside)
        return
      }
      let conversation = model.conversation
      Task { [weak self] in
        do {
          try await self?.model.regenerate(rowId, withoutReasoningEffort: withoutReasoningEffort)
        } catch {
          // The answer stays as it was; the refusal says why, in the words
          // a refused send uses, while the same chat still shows.
          guard let self else { return }
          PageLog.refused("regenerate", error, answering: self.answering())
          guard self.model.conversation == conversation else { return }
          self.regenerateRefused(NotSent(error))
        }
      }
    }

    private func regenerateRefused(_ reason: NotSent) {
      guard reason != .chatClosed, reason != .stopped, presentedViewController == nil else { return }
      let alert = UIAlertController(
        title: nil, message: TranscriptWords(strings).refusal(reason), preferredStyle: .alert)
      if reason == .notReady || reason == .composerHolds { alert.message = strings.nativeChatPageNotSent }
      if reason.opensStandardPage || reason == .composerHolds {
        alert.addAction(
          UIAlertAction(title: strings.nativeChatPageStepAside, style: .default) { [weak self] _ in
            self?.handOff?(.stepAside)
          })
      }
      alert.addAction(UIAlertAction(title: strings.ok, style: .cancel))
      present(alert, animated: true)
    }

    private func toggle(_ id: String) {
      if open.contains(id) { open.remove(id) } else { open.insert(id) }
      // Opening a row moves what follows; a reader still at the end after
      // it goes on following.
      let wasFollowing = following
      following = false
      applyItems { [weak self] in
        guard let self, wasFollowing else { return }
        self.collectionView.layoutIfNeeded()
        if self.collectionView.contentOffset.y >= self.collectionView.bottomOffset - 40 {
          self.following = true
        }
      }
    }

    /// Copy: the app's own text for the message (`messages.copyText`): a
    /// question's words as typed, an answer's (a response's, the version
    /// shown) cleaned as the app's clipboard takes them.
    private func copy(_ rowId: String) {
      let conversation = model.conversation
      Task { [weak self] in
        guard let self else { return }
        do {
          let text = try await self.model.copyText(of: rowId)
          guard !text.isEmpty else { return }
          UIPasteboard.general.string = text
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch {
          self.refused("copy", error, conversation: conversation)
        }
      }
    }

    /// Share: the same text as Copy, in the share sheet.
    private func share(_ rowId: String, from source: UIView?) {
      let conversation = model.conversation
      Task { [weak self, weak source] in
        guard let self else { return }
        do {
          let text = try await self.model.copyText(of: rowId)
          guard !text.isEmpty, self.model.conversation == conversation, self.presentedViewController == nil
          else { return }
          let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
          sheet.popoverPresentationController?.sourceView = source ?? self.view
          self.present(sheet, animated: true)
        } catch {
          self.refused("share", error, conversation: conversation)
        }
      }
    }

    private func selectText(_ rowId: String) {
      let text = NSMutableAttributedString()
      let members = rows[rowId].map { $0.group.isEmpty ? [rowId] : $0.group } ?? []
      for row in members.compactMap({ rows[$0] }) {
        for part in row.parts {
          guard case .markdown(let markdown) = part else { continue }
          for segment in TranscriptMarkdown.segments(markdown, style: renderer.style) {
            if text.length > 0 { text.append(NSAttributedString(string: "\n\n")) }
            switch segment {
            case .text(let attributed): text.append(attributed)
            case .code(_, let code), .math(let code):
              text.append(NSAttributedString(string: code, attributes: [.font: renderer.style.code, .foregroundColor: UIColor.label]))
            case .table(let cells):
              text.append(NSAttributedString(string: ChunkView.grid(cells), attributes: [.font: renderer.style.code, .foregroundColor: UIColor.label]))
            }
          }
        }
      }
      // For selecting only: its links would open by UIKit's own actions,
      // round the app's rule.
      text.removeAttribute(.link, range: NSRange(location: 0, length: text.length))
      let sheet = SelectTextController(text: text, done: strings.done, title: strings.nativeChatPageSelectText)
      let navigation = UINavigationController(rootViewController: sheet)
      navigation.overrideUserInterfaceStyle = overrideUserInterfaceStyle
      present(navigation, animated: true)
    }

    private func loadOlder() {
      olderFailed = false
      following = false
      reconfigure([Self.olderItem])
      Task {
        do {
          try await model.loadOlder()
        } catch {
          olderFailed = true
          reconfigure([Self.olderItem])
        }
      }
    }

    private func reconfigure(_ ids: [String]) {
      var snapshot = dataSource.snapshot()
      let present = ids.filter { snapshot.indexOfItem($0) != nil }
      guard !present.isEmpty else { return }
      snapshot.reconfigureItems(present)
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// A link from the answer: a citation opens its source, anything else
    /// opens only by the app's rule (`kAllowedExternalLinkSchemes`).
    private func openLink(_ url: URL, row: String) -> Bool {
      if url.scheme == "conduit-cite" {
        // A grouped citation names several: one opens, several are offered.
        guard let sources = rows[row]?.sources else { return false }
        let cited = TranscriptRules.citedSources(url, sources: sources.count).compactMap {
          index -> (label: String, url: URL)? in
          sources[index].url.flatMap(URL.init(string:)).map { (sources[index].label, $0) }
        }
        if cited.count == 1 { return openAllowed(cited[0].url) }
        guard cited.count > 1, presentedViewController == nil else { return false }
        let menu = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        for source in cited {
          menu.addAction(UIAlertAction(title: source.label, style: .default) { [weak self] _ in
            self?.openAllowed(source.url)
          })
        }
        menu.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
        menu.popoverPresentationController?.sourceView = view
        present(menu, animated: true)
        return true
      }
      return openAllowed(url)
    }

    @discardableResult
    private func openAllowed(_ url: URL) -> Bool {
      switch url.scheme?.lowercased() {
      case "http", "https":
        let safari = SFSafariViewController(url: url)
        safari.modalPresentationStyle = .overFullScreen
        present(safari, animated: true)
        return true
      case "mailto":
        UIApplication.shared.open(url)
        return true
      default:
        return false
      }
    }

    // MARK: VoiceOver

    /// Whether an item is an element with words of its own: a question, a
    /// chunk, a Thinking row, and a header that leads (no chunk follows).
    static func speaks(_ content: TranscriptItem.Content, leads: Bool) -> Bool {
      switch content {
      case .question, .chunk, .thinking: true
      case .header, .questionFiles: leads
      default: false
      }
    }

    /// An answer's links, read once per text of it; a server-written row's,
    /// from the reports and messages open in it.
    private func links(_ row: TranscriptRow) -> [(name: String, url: URL)] {
      if row.kind == .question {
        return ServerWrittenRows.openedMarkdown(row) { open.contains($0) }.flatMap(links(in:))
      }
      if let cached = linksCache[row.id], cached.parts == row.parts { return cached.links }
      var links: [(name: String, url: URL)] = []
      if row.kind == .answer {
        for part in row.parts {
          guard case .markdown(let markdown) = part else { continue }
          links += self.links(in: markdown)
        }
      }
      linksCache[row.id] = (row.parts, links)
      return links
    }

    private func links(in markdown: String) -> [(name: String, url: URL)] {
      var links: [(name: String, url: URL)] = []
      for case .text(let text) in TranscriptMarkdown.segments(markdown, style: renderer.style) {
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
          guard let url = value as? URL ?? (value as? String).flatMap(URL.init(string:)) else { return }
          let name = text.attributedSubstring(from: range).string
            .trimmingCharacters(in: .whitespacesAndNewlines)
          links.append((name.isEmpty ? url.absoluteString : name, url))
        }
      }
      return links
    }

    /// A message's actions for VoiceOver: a question's menu; an answer's
    /// bar (its response's), Select Text, its links and the standard page.
    private func accessibilityActions(_ row: TranscriptRow) -> [UIAccessibilityCustomAction] {
      let aside = UIAccessibilityCustomAction(name: strings.nativeChatPageStepAside) { [weak self] _ in
        self?.handOff?(.stepAside)
        return true
      }
      if row.kind == .question {
        // A server-written row's opened report: its links, as an answer's.
        let links = links(row).map { link in
          UIAccessibilityCustomAction(name: link.name) { [weak self] _ in
            self?.openLink(link.url, row: row.id) ?? false
          }
        }
        return links + row.menu.map { action in
          let name =
            switch action {
            case .edit: strings.edit
            case .copy: strings.copy
            case .delete: strings.delete
            }
          return UIAccessibilityCustomAction(name: name) { [weak self] _ in
            switch action {
            case .edit: self?.edit(row.id)
            case .copy: self?.copy(row.id)
            case .delete: self?.delete(row.id)
            }
            return true
          }
        }
      }
      // Every item of a response speaks for it; its bar is on its last row.
      let owner = rows.values.first { $0.group.contains(row.id) } ?? row
      let cellActions = actions(for: owner.id)
      let bar = (owner.bar.inline + owner.bar.more).filter(\.enabled).map { state in
        UIAccessibilityCustomAction(name: ActionBarWords.title(state, strings: strings)) { _ in
          ActionBarWords.run(state, actions: cellActions)
          return true
        }
      }
      let select = UIAccessibilityCustomAction(name: strings.nativeChatPageSelectText) { [weak self] _ in
        self?.selectText(owner.id)
        return true
      }
      // The links inside the answer, whose text views VoiceOver does not
      // reach (each chunk speaks for its own): each opens by the app's rule.
      let links = links(row).map { link in
        UIAccessibilityCustomAction(name: link.name) { [weak self] _ in
          self?.openLink(link.url, row: row.id) ?? false
        }
      }
      return bar + [select] + links + [aside]
    }
  }

  /// Where the page logs a refusal (`RefusalLog`: fixed words only).
  enum PageLog {
    static let log = Logger(subsystem: "app.cogwheel.conduit", category: "native-chat-page")

    static func refused(_ action: String, _ error: Error, answering: Bool, heldAside: Bool = false) {
      let unwrapped = (error as? RefusalHeldAside)?.refusal ?? error
      // Fixed words only (`RefusalLog`): public.
      log.notice("\(RefusalLog.line(action, unwrapped, answering: answering, heldAside: heldAside), privacy: .public)")
    }
  }

  /// A display link holds its target strongly: this breaks the cycle.
  private final class FrameTarget {
    let onFrame: (Double) -> Void
    init(_ onFrame: @escaping (Double) -> Void) { self.onFrame = onFrame }
    @objc func frame(_ link: CADisplayLink) { onFrame(link.timestamp) }
  }

  /// A whole answer in one text view, to select any part of it.
  final class SelectTextController: UIViewController {
    private let text: NSAttributedString
    private let done: String

    init(text: NSAttributedString, done: String, title: String) {
      self.text = text
      self.done = done
      super.init(nibName: nil, bundle: nil)
      navigationItem.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      let textView = UITextView(usingTextLayoutManager: true)
      // Selectable, never editable: VoiceOver reads it as text, not a field.
      textView.isEditable = false
      textView.isSelectable = true
      textView.accessibilityTraits = .staticText
      textView.attributedText = text
      textView.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
      textView.frame = view.bounds
      textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(textView)
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }
  }
  /// An answer's usage, as Flutter's popover shows it: a title, a line per
  /// figure (label, value, and a detail under the value), and a note when
  /// some steps reported none. A popover on the phone too.
  final class UsageController: UIViewController, UIPopoverPresentationControllerDelegate {
    private let heading: String
    private let rows: [UsageRows.Row]
    private let note: String?

    init(title: String, rows: [UsageRows.Row], note: String?) {
      heading = title
      self.rows = rows
      self.note = note
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      let stack = UIStackView()
      stack.axis = .vertical
      stack.spacing = 10
      stack.translatesAutoresizingMaskIntoConstraints = false
      let title = PageItemCell.label(.headline, .label)
      title.text = heading
      title.accessibilityTraits = .header
      stack.addArrangedSubview(title)
      for row in rows {
        let label = PageItemCell.label(.subheadline, .secondaryLabel)
        label.text = row.label
        let value = PageItemCell.label(.subheadline, .label)
        value.text = row.value
        value.textAlignment = .natural
        let line = UIStackView(arrangedSubviews: [label, value])
        line.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
        line.spacing = 12
        line.distribution = .fill
        value.setContentHuggingPriority(.required, for: .horizontal)
        let cell = UIStackView(arrangedSubviews: [line])
        cell.axis = .vertical
        cell.spacing = 2
        if let detail = row.detail {
          let small = PageItemCell.label(.caption1, .secondaryLabel)
          small.text = detail
          small.textAlignment = .right
          cell.addArrangedSubview(small)
        }
        // One element per figure: its label, value and detail together.
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.label
        cell.accessibilityValue = [row.value, row.detail].compactMap { $0 }.joined(separator: ", ")
        stack.addArrangedSubview(cell)
      }
      if let note {
        let small = PageItemCell.label(.footnote, .secondaryLabel)
        small.text = note
        stack.addArrangedSubview(small)
      }
      let scroll = UIScrollView()
      scroll.translatesAutoresizingMaskIntoConstraints = false
      scroll.addSubview(stack)
      view.addSubview(scroll)
      NSLayoutConstraint.activate([
        scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
        stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
        stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
        stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16),
      ])
      let width: CGFloat = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 360 : 300
      let fits = stack.systemLayoutSizeFitting(
        CGSize(width: width - 32, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
      preferredContentSize = CGSize(width: width, height: min(fits.height + 32, 480))
    }

    func adaptivePresentationStyle(
      for controller: UIPresentationController, traitCollection: UITraitCollection
    ) -> UIModalPresentationStyle { .none }
  }

#endif
