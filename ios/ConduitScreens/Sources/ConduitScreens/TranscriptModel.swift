import ConduitProtocol
import Foundation

/// One row of the measuring transcript: a question, or an answer.
public struct TranscriptRow: Equatable, Sendable, Identifiable {
  public enum Kind: Equatable, Sendable { case question, answer }

  public enum Part: Equatable, Sendable {
    /// The user's words, as typed.
    case plain(String)
    /// Answer markdown, as the wire promises it.
    case markdown(String)
    /// Something this stage does not draw, named in a plain line.
    case note(String)
  }

  public var id: String
  public var kind: Kind
  public var parts: [Part]
  /// The model name the row shows above it, when the core's grouping rule
  /// says it shows one.
  public var header: String?
  /// Whether the row ends its response and carries the action bar.
  public var ownsBar: Bool
  /// An answer still streaming, or ended and not yet read back stored.
  public var live: Bool
}

/// The app's open chat as the measuring transcript shows it: opened with
/// `chats.open` and `chats.get`, its answers streamed through `TurnFrames`,
/// following the app as it opens another chat or the chat gets another id.
/// The first client of #1484's open chat and #1496's new-only frames.
@MainActor
public final class TranscriptModel {
  public enum Status: Equatable, Sendable {
    case starting
    /// The app shows a new chat that has no answer yet.
    case newChat
    case loading
    case ready
    case failed(ErrorCode)
  }

  /// For measuring: when each step of opening the chat ended, and each
  /// answer's start and end.
  public enum Milestone: Equatable, Sendable {
    case opened
    case subscribed
    /// A read of the stored copy goes out, for these reasons
    /// (`ReadReason`'s names), folded.
    case reading([String])
    case fetched(messages: Int)
    case started(String)
    case ended(String)
  }

  /// An answer while it streams, and after its end until the stored copy
  /// holds it finished.
  public struct Live: Equatable, Sendable {
    public var model: String?
    public var blocks: [MessageBlockDto]?
    public var text: String?
    /// The answer's text from its end (`turn.completed`, or what had
    /// streamed when it failed), never from its last frame.
    public var finalText: String?
    public var ended = false
    public var failure: String?
  }

  public private(set) var status: Status = .starting
  /// The chat followed; nil for a new chat.
  public private(set) var chatId: String?
  public private(set) var rows: [TranscriptRow] = []
  public private(set) var live: [String: Live] = [:]
  /// Told when rows come or go, or the chat changes.
  public var onRows: (() -> Void)?
  /// Told when a live answer's content changed, by its id: only its row.
  public var onLive: ((String) -> Void)?
  public var onMilestone: ((Milestone) -> Void)?

  private let client: ScreenHostClient
  private let retryDelay: Duration
  private let foldDelay: Duration
  private let sleep: @Sendable (Duration) async -> Void
  private var token: AnyObject?
  private var stopped = false
  /// Bumped by each change of the chat followed: replies asked before one
  /// are out of date.
  private var revision = 0
  /// Server ids given while `chats.open` is out, old id to new.
  private var remapsWhileAsking: [String: String]?
  /// The host keeps the last subscription to reach it, so one goes out at a
  /// time, the next after its reply.
  private var subscriptionsWanted = 0
  /// The wants the last completed subscribe covered.
  private var subscriptionsServed = 0
  private var subscribing = false
  /// The chat changed since it was last read: read it after subscribing,
  /// for this reason.
  private var readAfterSubscribing: ReadReason?
  /// Callers waiting for the subscription they asked for to have gone out.
  private var subscribeWaiters: [CheckedContinuation<Void, Never>] = []
  private var reading = false
  private var readAgain = false
  /// The reasons asked since the last read went out, in order.
  private var pendingReasons: [ReadReason] = []
  private var frames = TurnFrames()
  /// Answers out of step since a reset was last asked for: asked once.
  private var awaitingReset: Set<String> = []
  private(set) var stored: [ChatMessageDto] = []
  private var hasOlder = false
  /// Live answers in the order they started, for those not stored yet.
  private var liveOrder: [String] = []
  private var rowIndex: [String: Int] = [:]
  private static let tries = 3

  public init(
    client: ScreenHostClient,
    retryDelay: Duration = .milliseconds(500),
    foldDelay: Duration = .milliseconds(300),
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.client = client
    self.retryDelay = retryDelay
    self.foldDelay = foldDelay
    self.sleep = sleep
  }

  /// Follows the app's open chat from now on, across new sessions.
  public func start() async {
    stopped = false
    if token == nil { token = client.watch { [weak self] event in self?.take(event) } }
    await follow()
  }

  /// Lets go of the chat: subscribes to nothing and holds nothing, so
  /// what is measured after it carries no copy of the chat here.
  public func stop() async {
    stopped = true
    token = nil
    forget()
    stored = []
    rows = []
    rowIndex = [:]
    revision += 1
    chatId = nil
    await subscribe(upTo: wantSubscription())
  }

  /// Sends `text` in the app's open chat, as the app's composer would.
  public func send(_ text: String) async throws {
    _ = try await client.call(
      Methods.TurnsSend.self, SendTurn(chatId: chatId, text: text, openChat: true))
  }

  // MARK: Following

  private func follow() async {
    revision += 1
    let asked = revision
    for attempt in 1...Self.tries {
      remapsWhileAsking = [:]
      do {
        let open = try await client.call(Methods.ChatsOpen.self)
        guard asked == revision, !stopped else { return }
        var chatId = open.chatId
        while let id = chatId, let moved = remapsWhileAsking?.removeValue(forKey: id) {
          chatId = moved
        }
        remapsWhileAsking = nil
        onMilestone?(.opened)
        if chatId != self.chatId {
          // Another chat: none of the old one is shown while it loads, nor
          // if its read fails. The same chat keeps its rows meanwhile.
          forget()
          stored = []
          hasOlder = false
          self.chatId = chatId
          status = chatId == nil ? .newChat : .loading
          rebuild()
        }
        self.chatId = chatId
        readAfterSubscribing = .open
        await subscribe(upTo: wantSubscription())
        return
      } catch {
        guard asked == revision, !stopped else { return }
        remapsWhileAsking = nil
        guard attempt < Self.tries else {
          status = .failed((error as? RpcError)?.code ?? .internal)
          onRows?()
          return
        }
        await sleep(retryDelay)
        guard asked == revision, !stopped else { return }
      }
    }
  }

  /// Follows `chatId` from now on, with nothing kept of the chat left.
  private func move(to chatId: String?) {
    revision += 1
    remapsWhileAsking = nil
    forget()
    stored = []
    hasOlder = false
    self.chatId = chatId
    status = chatId == nil ? .newChat : .loading
    rebuild()
    readAfterSubscribing = .open
    let want = wantSubscription()
    Task { await self.subscribe(upTo: want) }
  }

  /// A subscribe for what the model follows now has not completed yet.
  private var subscriptionPending: Bool { subscriptionsServed < subscriptionsWanted }

  /// Records that what the model follows now must be subscribed, at the
  /// moment it changes and before any task is made: a subscribe already out
  /// then sends again for it before it lets a read go.
  private func wantSubscription() -> Int {
    subscriptionsWanted += 1
    return subscriptionsWanted
  }

  /// Subscribes to the chat followed now (nothing once stopped), and
  /// returns once a subscribe covering `want` has gone out. One goes out at
  /// a time, and it sends again while newer wants have come, so the read a
  /// change asks for goes only after a subscribe naming its chat.
  private func subscribe(upTo want: Int) async {
    guard subscriptionsServed < want else { return }
    guard !subscribing else {
      // The one out sends again for this want before it ends.
      await withCheckedContinuation { subscribeWaiters.append($0) }
      return
    }
    subscribing = true
    repeat {
      let sending = subscriptionsWanted
      let scopes = stopped ? [] : chatId.map { [$0] } ?? []
      _ = try? await client.call(Methods.EventsSubscribe.self, EventSubscription(scopes: scopes))
      subscriptionsServed = sending
    } while subscriptionsServed < subscriptionsWanted
    subscribing = false
    let waiters = subscribeWaiters
    subscribeWaiters = []
    waiters.forEach { $0.resume() }
    guard !stopped else { return }
    guard let reason = readAfterSubscribing else {
      // What asked while the subscription was out goes now.
      if let waiting = pendingReasons.first { read(waiting) }
      return
    }
    readAfterSubscribing = nil
    if reason == .open { onMilestone?(.subscribed) }
    if chatId == nil {
      status = .newChat
      rebuild()
    } else {
      // Read after subscribing: an answer that ends in between is in the
      // stored copy, and what asked meanwhile goes with it.
      read(reason)
    }
  }

  /// Why the stored copy is read.
  public enum ReadReason: String, Sendable {
    /// The chat was opened, or the app opened another: read at once.
    case open
    /// An answer started: its question is in the stored copy.
    case turnStart = "turn-start"
    /// An answer ended: its final blocks are in the stored copy.
    case turnEnd = "turn-end"
    /// The host said the chat changed (`chats.changed`).
    case changed
    /// The chat got a new id (`route.remap`): read under it at once.
    case remap
  }

  /// Reads the stored copy. Every read but the open waits `foldDelay`, and
  /// whatever else asks meanwhile folds into it; one read is out at a time,
  /// and asks while it is out fold into one more. A change while an answer
  /// streams waits for that answer's end, which reads anyway: the live
  /// answer is drawn from its frames.
  private func read(_ reason: ReadReason) {
    guard chatId != nil, !stopped else { return }
    if !pendingReasons.contains(reason) { pendingReasons.append(reason) }
    if reason == .changed, live.values.contains(where: { !$0.ended }) { return }
    // No read goes out while the chat's subscription is out (`chats.changed`
    // is unscoped, and can come first): the subscribe's end reads.
    if subscriptionPending { return }
    if reading {
      readAgain = true
      return
    }
    reading = true
    Task {
      repeat {
        let before = revision
        if !pendingReasons.contains(.open) && !pendingReasons.contains(.remap) {
          await sleep(foldDelay)
        }
        // Another chat opened during the wait: what asked was for the old
        // one, and the new one reads once subscribed. Go on only if it has
        // asked by now.
        if revision != before || pendingReasons.isEmpty || subscriptionPending {
          readAgain = !pendingReasons.isEmpty && !subscriptionPending
          continue
        }
        // What asked during the wait goes out with this read; only what
        // asks while it is out needs one more.
        readAgain = false
        let asked = revision
        guard let id = chatId, !stopped else { break }
        let reasons = pendingReasons
        pendingReasons = []
        onMilestone?(.reading(reasons.map(\.rawValue)))
        do {
          let result = try await client.call(Methods.ChatsGet.self, ChatRef(id: id))
          // A reply for an id the chat no longer has (it got its server id
          // meanwhile) may be empty: the read under the new id replaces it.
          guard asked == revision, !stopped, id == chatId else { continue }
          apply(result.chat)
        } catch {
          guard asked == revision, !stopped, id == chatId, stored.isEmpty else { continue }
          status = .failed((error as? RpcError)?.code ?? .internal)
          onRows?()
        }
      } while readAgain && !stopped
      reading = false
    }
  }

  private func apply(_ detail: ChatDetail?) {
    stored = detail?.messages.filter { $0.role == "user" || $0.role == "assistant" } ?? []
    hasOlder = detail?.hasOlder ?? false
    // An ended answer the stored copy holds finished is drawn from it.
    for message in stored where !message.streaming && live[message.id]?.ended == true {
      live[message.id] = nil
    }
    status = .ready
    onMilestone?(.fetched(messages: detail?.messages.count ?? 0))
    rebuild()
  }

  private func forget() {
    pendingReasons = []
    frames.removeAll()
    awaitingReset = []
    live = [:]
    liveOrder = []
  }

  // MARK: Events

  private func take(_ event: HostConnectionEvent) {
    guard !stopped else { return }
    switch event {
    // A new session holds no subscription, and has sent no frame.
    case .connected:
      forget()
      rebuild()
      // The new session holds no subscription until it has subscribed: no
      // read goes out before then.
      _ = wantSubscription()
      Task { await self.follow() }
    case .event(_, .success(let event)):
      take(event)
    default:
      break
    }
  }

  private func take(_ event: ConduitEvent) {
    switch event {
    // Only the chat followed: another's events can still arrive until the
    // host has taken the new subscription.
    // The host sends it again on every subscribe of a session that asked
    // for new-only frames: the answer keeps what it has until the reset
    // frames that follow, and its row stays one row.
    case .turnStarted(let e) where e.chatId == chatId:
      frames.forget([e.messageId] + e.companionIds)
      awaitingReset.subtract([e.messageId] + e.companionIds)
      guard live[e.messageId] == nil || live[e.messageId]?.ended == true else { return }
      live[e.messageId] = Live(model: e.model)
      if !liveOrder.contains(e.messageId) { liveOrder.append(e.messageId) }
      onMilestone?(.started(e.messageId))
      // A Compare Models turn's other answers start with it: each has its
      // own run (their rows come with their frames).
      for companion in e.companionIds
      where companion != e.messageId && (live[companion] == nil || live[companion]?.ended == true) {
        onMilestone?(.started(companion))
      }
      rebuild()
      // The question is in the stored copy.
      read(.turnStart)
    case .turnDelta(let e) where e.chatId == chatId:
      guard took(frames.apply(e), e.messageId) else { return }
      live[e.messageId, default: Live()].text = frames.text(e.messageId)
      changed(e.messageId)
    case .turnBlocks(let e) where e.chatId == chatId:
      guard took(frames.apply(e), e.messageId) else { return }
      live[e.messageId, default: Live()].blocks = frames.blocks(e.messageId)
      changed(e.messageId)
    case .turnCompleted(let e) where e.chatId == chatId:
      end(e.messageId) { $0.finalText = e.text }
    case .turnFailed(let e) where e.chatId == chatId:
      end(e.messageId) {
        $0.failure = e.code
        $0.finalText = e.partialText
        if $0.text == nil { $0.text = e.partialText }
      }
    // Unscoped: a fallback for a lost end. A held answer is gone; the
    // stored copy shows the question waiting.
    case .turnFinished(let e) where e.chatId == chatId:
      if e.held {
        live[e.messageId] = nil
        rebuild()
        read(.turnEnd)
      } else if live[e.messageId]?.ended == false {
        end(e.messageId) { if !e.ok { $0.failure = e.code ?? "failed" } }
      }
    case .chatsChanged(let e) where e.chatId == nil || e.chatId == chatId:
      read(.changed)
    case .chatsOpenChanged(let open):
      move(to: open.chatId)
    // While `chats.open` is out its reply decides the chat followed: a
    // server id given meanwhile is kept for it.
    case .routeRemap(let remap) where remapsWhileAsking != nil:
      remapsWhileAsking?[remap.fromId] = remap.toId
    // The app's chat got a new id: the app keeps it open (no
    // `chats.openChanged`), and its events come under the new id.
    case .routeRemap(let remap) where chatId != nil && remap.fromId == chatId:
      // The rows stay as they are; the chat is read under its new id once
      // that is subscribed. A read out for the old id is dropped, and one
      // waiting to fold never goes: the new id's read covers what it asked.
      revision += 1
      pendingReasons = []
      chatId = remap.toId
      if readAfterSubscribing == nil { readAfterSubscribing = .remap }
      let want = wantSubscription()
      Task { await self.subscribe(upTo: want) }
    default:
      break
    }
  }

  /// Whether a frame was taken. The first out of step for an answer asks
  /// for a reset: subscribing again starts every answer from one.
  private func took(_ outcome: TurnFrames.Outcome, _ id: String) -> Bool {
    guard outcome == .outOfStep else {
      awaitingReset.remove(id)
      return true
    }
    if awaitingReset.insert(id).inserted {
      let want = wantSubscription()
      Task { await self.subscribe(upTo: want) }
    }
    return false
  }

  private func end(_ id: String, _ update: (inout Live) -> Void) {
    var answer = live[id] ?? Live()
    // Out of step and not reset since: what its frames gave is not the
    // answer, and the end's own text stands until the stored copy is read.
    if awaitingReset.contains(id) {
      answer.blocks = nil
      answer.text = nil
    }
    update(&answer)
    let first = !answer.ended
    answer.ended = true
    live[id] = answer
    frames.forget([id])
    awaitingReset.remove(id)
    if first { onMilestone?(.ended(id)) }
    changed(id)
    read(.turnEnd)
  }

  /// A live answer's content changed: its row alone, or every row when it
  /// has none yet.
  private func changed(_ id: String) {
    guard let index = rowIndex[id], let answer = live[id] else {
      if !liveOrder.contains(id) { liveOrder.append(id) }
      rebuild()
      onLive?(id)
      return
    }
    rows[index].parts = Self.parts(answer)
    rows[index].live = true
    onLive?(id)
  }

  // MARK: Rows

  private func rebuild() {
    var built: [TranscriptRow] = []
    var names: [String?] = []
    var groupRows: [TranscriptGrouping.Row] = []
    var storedIds = Set<String>()
    for message in stored {
      storedIds.insert(message.id)
      let isUser = message.role == "user"
      let answer = live[message.id]
      built.append(
        TranscriptRow(
          id: message.id, kind: isUser ? .question : .answer,
          parts: isUser ? Self.questionParts(message) : answer.map(Self.parts) ?? Self.parts(message),
          header: nil, ownsBar: false, live: answer != nil))
      let name = message.modelName ?? message.model
      names.append(name)
      groupRows.append(
        .init(isUser: isUser, hasVersions: !isUser && !message.versions.isEmpty, displayModelName: name))
    }
    for id in liveOrder where !storedIds.contains(id) {
      guard let answer = live[id] else { continue }
      built.append(
        TranscriptRow(
          id: id, kind: .answer, parts: Self.parts(answer), header: nil, ownsBar: false, live: true))
      names.append(answer.model)
      groupRows.append(.init(isUser: false, displayModelName: answer.model))
    }
    let placements = TranscriptGrouping.resolve(groupRows, followsUnloadedRows: hasOlder)
    for index in built.indices {
      built[index].ownsBar = placements[index].bar
      if placements[index].header, built[index].kind == .answer {
        built[index].header = names[index] ?? ""
      }
    }
    rows = built
    rowIndex = Dictionary(uniqueKeysWithValues: built.enumerated().map { ($1.id, $0) })
    onRows?()
  }

  static func questionParts(_ message: ChatMessageDto) -> [TranscriptRow.Part] {
    var parts: [TranscriptRow.Part] = [.plain(message.content)]
    if !message.files.isEmpty { parts.append(.note("\(message.files.count) files (not drawn in M1)")) }
    return parts
  }

  static func parts(_ message: ChatMessageDto) -> [TranscriptRow.Part] {
    if message.blocks.isEmpty { return message.content.isEmpty ? [] : [.markdown(message.content)] }
    return parts(message.blocks)
  }

  static func parts(_ answer: Live) -> [TranscriptRow.Part] {
    if let blocks = answer.blocks { return parts(blocks) }
    return (answer.finalText ?? answer.text).map { [.markdown($0)] } ?? []
  }

  static func parts(_ blocks: [MessageBlockDto]) -> [TranscriptRow.Part] {
    blocks.map { block in
      switch block.kind {
      case .text, .alert: .markdown(block.markdown ?? "")
      default: .note("\(block.kind.rawValue) (not drawn in M1)")
      }
    }
  }
}
