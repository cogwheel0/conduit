// Debug builds only: no App Store or TestFlight build compiles it.
#if DEBUG
  import ConduitProtocol
  import Foundation

  /// Follows the chat the app has open (`chats.open`) and records what the
  /// host sends for it, newest last: a check that a native screen hears
  /// every answer in the app's chat, whoever started it. Each answer is put
  /// together from its frames (`TurnFrames`), whole or carrying only what is
  /// new, and its end gives both lengths.
  ///
  /// Each row is also handed to `log`, naming a turn by its order and giving
  /// lengths and codes only: never words, ids or titles.
  @MainActor
  public final class OpenChatProbe {
    public struct Row: Equatable, Sendable {
      public var event: String
      /// The answer the event is about.
      public var turn: String?
      /// Characters of the answer so far, as the host counts them (UTF-16).
      public var textLength: Int?
      /// Blocks of the answer so far (`turn.blocks`).
      public var blocks: Int?
      /// At an answer's end: its text as put together from the frames, in
      /// UTF-16 code units, to compare with `textLength`.
      public var assembled: Int?
      /// At an answer's end: whether that text is the final one, but for
      /// the white space either ends with (the host's last streamed text
      /// can end in a newline its final text drops).
      public var sameWords: Bool?
      /// The open chat (`chats.open`, `chats.openChanged`); nil for a new
      /// chat.
      public var chatId: String?
      /// An error code or how an answer ended.
      public var failure: String?
    }

    public private(set) var rows: [Row] = []
    /// The chat followed now; nil for a new chat or before `start`.
    public private(set) var chatId: String?
    public private(set) var following = false
    /// Told after each change of `rows`.
    public var onChange: (() -> Void)?

    private let client: ScreenHostClient
    private let log: (String) -> Void
    private var token: AnyObject?
    private var ordinals: [String: Int] = [:]
    /// Bumped by each change of the chat followed: a `chats.open` reply
    /// asked before one is out of date.
    private var revision = 0
    /// Server ids given while `chats.open` is out, old id to new: its reply
    /// may name a chat by the id it had when the reply was made.
    private var remapsWhileAsking: [String: String]?
    /// Bumped by each subscription wanted. The host keeps the last one to
    /// reach it, so one goes out at a time, the next after its reply.
    private var subscriptionsWanted = 0
    private var subscribing = false
    private var frames = TurnFrames()
    /// Answers out of step since a reset was last asked for: asked once.
    private var awaitingReset: Set<String> = []
    private static let limit = 500

    public init(client: ScreenHostClient, log: @escaping (String) -> Void) {
      self.client = client
      self.log = log
    }

    /// Follows the app's open chat from now on, across new sessions.
    public func start() async {
      if token == nil {
        token = client.watch { [weak self] event in self?.take(event) }
      }
      following = true
      await follow()
    }

    /// Stops following: another screen has taken the session's one
    /// subscription (the measuring transcript). Nothing more is recorded
    /// until `start()` again.
    public func stopFollowing() {
      following = false
      revision += 1
      onChange?()
    }

    public func clear() {
      rows = []
      onChange?()
    }

    private func follow() async {
      revision += 1
      let asked = revision
      remapsWhileAsking = [:]
      do {
        let open = try await client.call(Methods.ChatsOpen.self)
        guard asked == revision else { return }
        var chatId = open.chatId
        while let id = chatId, let moved = remapsWhileAsking?.removeValue(forKey: id) {
          chatId = moved
        }
        remapsWhileAsking = nil
        record(Row(event: "chats.open", chatId: chatId))
        await subscribe(to: chatId, revision: asked)
      } catch {
        guard asked == revision else { return }
        var chatId = self.chatId
        while let id = chatId, let moved = remapsWhileAsking?.removeValue(forKey: id) {
          chatId = moved
        }
        remapsWhileAsking = nil
        record(Row(event: "chats.open", failure: Self.code(error)))
        // The chat still followed got its server id meanwhile.
        if chatId != self.chatId { move(to: chatId) }
      }
    }

    /// Follows `chatId` from now on: the app opened it, or it moved to its
    /// server id.
    private func move(to chatId: String?) {
      revision += 1
      let moved = revision
      remapsWhileAsking = nil
      self.chatId = chatId
      Task { await self.subscribe(to: chatId, revision: moved) }
    }

    /// A session has one interest set: the followed chat's scope, and the
    /// session-wide events every session gets anyway. Only the latest change
    /// of the chat followed subscribes: tasks need not run in order.
    private func subscribe(to chatId: String?, revision asked: Int) async {
      guard asked == revision else { return }
      self.chatId = chatId
      subscriptionsWanted += 1
      guard !subscribing else { return }
      subscribing = true
      defer { subscribing = false }
      var sent: Int
      repeat {
        sent = subscriptionsWanted
        do {
          _ = try await client.call(
            Methods.EventsSubscribe.self,
            EventSubscription(scopes: self.chatId.map { [$0] } ?? []))
        } catch {
          record(Row(event: "events.subscribe", failure: Self.code(error)))
        }
      } while sent != subscriptionsWanted
    }

    private func take(_ event: HostConnectionEvent) {
      guard following else { return }
      switch event {
      // A new session holds no subscription, and has sent no frame.
      case .connected:
        frames.removeAll()
        awaitingReset = []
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
      case .turnStarted(let e) where e.chatId == chatId:
        frames.forget([e.messageId] + e.companionIds)
        record(Row(event: "turn.started", turn: e.messageId))
      case .turnDelta(let e) where e.chatId == chatId:
        guard took(frames.apply(e), "turn.delta", e.messageId) else { return }
        record(Row(event: "turn.delta", turn: e.messageId, textLength: frames.textLength(e.messageId)))
      case .turnBlocks(let e) where e.chatId == chatId:
        guard took(frames.apply(e), "turn.blocks", e.messageId) else { return }
        record(Row(event: "turn.blocks", turn: e.messageId, blocks: frames.blocks(e.messageId)?.count))
      case .turnCompleted(let e) where e.chatId == chatId:
        record(
          Row(
            event: "turn.completed", turn: e.messageId, textLength: e.text.utf16.count,
            assembled: frames.textLength(e.messageId),
            sameWords: frames.text(e.messageId).map { Self.sameWords($0, e.text) }))
        ended(e.messageId)
      case .turnFailed(let e) where e.chatId == chatId:
        record(
          Row(
            event: "turn.failed", turn: e.messageId, textLength: e.partialText.utf16.count,
            assembled: frames.textLength(e.messageId),
            sameWords: frames.text(e.messageId).map { Self.sameWords($0, e.partialText) },
            failure: e.code))
        ended(e.messageId)
      // Unscoped: every chat's end reaches every session.
      case .turnFinished(let e) where e.chatId == chatId:
        record(
          Row(
            event: "turn.finished", turn: e.messageId,
            failure: e.code ?? (e.queued ? "queued" : e.held ? "held" : nil)))
      case .chatsOpenChanged(let open):
        // The chat left is followed no more: nothing of its answers is kept.
        frames.removeAll()
        awaitingReset = []
        move(to: open.chatId)
        record(Row(event: "chats.openChanged", chatId: open.chatId))
      // While `chats.open` is out its reply decides the chat followed, which
      // may be another by now: a server id given meanwhile is kept for it.
      case .routeRemap(let remap) where remapsWhileAsking != nil:
        remapsWhileAsking?[remap.fromId] = remap.toId
      // The app's chat got a new id (its server id, or a Hermes answer
      // continued in another session): the app keeps it open (no
      // `chats.openChanged`), and its events come under the new id from now on.
      case .routeRemap(let remap) where chatId != nil && remap.fromId == chatId:
        move(to: remap.toId)
        record(Row(event: "route.remap", chatId: remap.toId))
      default:
        break
      }
    }

    /// Whether a frame was taken. One out of step is recorded, and the first
    /// for its answer asks for a reset: subscribing again starts every answer
    /// the session watches from a reset.
    private func took(_ outcome: TurnFrames.Outcome, _ event: String, _ turn: String) -> Bool {
      guard outcome == .outOfStep else {
        awaitingReset.remove(turn)
        return true
      }
      record(Row(event: event, turn: turn, failure: "outOfStep"))
      if awaitingReset.insert(turn).inserted {
        let asked = revision
        Task { await self.subscribe(to: self.chatId, revision: asked) }
      }
      return false
    }

    /// An answer that has ended is held no longer.
    private func ended(_ turn: String) {
      frames.forget([turn])
      awaitingReset.remove(turn)
    }

    private static func sameWords(_ a: String, _ b: String) -> Bool {
      func trimmed(_ text: String) -> Substring {
        var end = text.endIndex
        while end > text.startIndex, text[text.index(before: end)].isWhitespace {
          end = text.index(before: end)
        }
        return text[..<end]
      }
      return trimmed(a) == trimmed(b)
    }

    private func record(_ row: Row) {
      rows.append(row)
      if rows.count > Self.limit { rows.removeFirst(rows.count - Self.limit) }
      log(line(row))
      onChange?()
    }

    private func line(_ row: Row) -> String {
      var parts = [row.event]
      if let turn = row.turn {
        let ordinal = ordinals[turn] ?? (ordinals.count + 1)
        ordinals[turn] = ordinal
        parts.append("turn \(ordinal)")
      }
      if let length = row.textLength { parts.append("length \(length)") }
      if let blocks = row.blocks { parts.append("blocks \(blocks)") }
      if let assembled = row.assembled { parts.append("assembled \(assembled)") }
      if let same = row.sameWords { parts.append(same ? "same" : "differs") }
      if row.event.hasPrefix("chats.") || row.event == "route.remap", row.failure == nil {
        parts.append(row.chatId == nil ? "new chat" : "a chat")
      }
      if let failure = row.failure { parts.append(failure) }
      return parts.joined(separator: " ")
    }

    private static func code(_ error: Error) -> String {
      guard let code = (error as? RpcError)?.code else { return "other" }
      if case .other = code { return "other" }
      return code.rawValue
    }
  }
#endif
