import ConduitProtocol
import Foundation

/// What Delete on a row takes changed between its confirmation and the
/// delete: nothing was deleted.
public struct DeleteTargetChanged: Error, Equatable {}

/// One row of the transcript: a question, or an answer.
public struct TranscriptRow: Equatable, Sendable, Identifiable {
  public enum Kind: Equatable, Sendable { case question, answer }

  public enum Part: Equatable, Sendable {
    /// The user's words, as typed.
    case plain(String)
    /// Answer markdown, as the wire promises it.
    case markdown(String)
    /// A block drawn as a row of its own: reasoning, tool calls, details,
    /// code runs, the status timeline, an error, files, a compaction, a
    /// Hermes reply's changed files; an answer's embeds, a card each.
    case block(MessageBlockDto)
    /// Something the page does not draw, named in a compact row that opens
    /// the standard chat page.
    case aside(Aside)
    /// A running answer with nothing else on screen yet (the core's rule).
    case thinking
    /// An answer waiting in the offline queue, with Retry and Cancel.
    case queued(QueuedCompletionDto)
  }

  /// What a step-aside row names.
  public enum Aside: Equatable, Sendable {
    /// An MCP App, by its tool's name: its calls need prompts the page does
    /// not draw.
    case mcpApp(String)
  }

  /// Where the shown answer stands among its versions (`n / m`).
  public struct Pager: Equatable, Sendable {
    public var position: Int
    public var count: Int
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
  /// A question's attachments.
  public var files: [ChatFileDto] = []
  /// A question the server holds until the reply running before it ends.
  public var held = false
  /// The answer on screen has finished: its action row may show.
  public var finished = true
  /// What the shown answer cites, in the order its `conduit-cite:` links
  /// count them.
  public var sources: [ChatSourceDto] = []
  /// The follow-ups it offers (the core's rule): the last finished answer's.
  public var followUps: [String] = []
  public var pager: Pager?
  /// The words Copy, Share and Select Text take: a question's as typed; an
  /// answer's as stored, for the shown version.
  public var text = ""
  /// The rows the bar acts on, by id, when it owns one.
  public var group: [String] = []
  /// A question sent from this page that did not go, and why.
  public var notSent: NotSent?
  /// The bar's actions, by the core's footer rule, when it owns one.
  public var bar = BarActions()
  /// A question's long-press menu, by the core's rule.
  public var menu: [UserMessageAction] = []
  /// What the shown answer reported it used.
  public var usage: ChatUsageDto?
  /// Open WebUI compacted the chat here: the summary sent in place of the
  /// messages before.
  public var contextSummary: String?
  /// The version shown in the answer's place, as an index into its
  /// versions; nil for the answer itself.
  public var version: Int?
  /// A Compare Models answer's columns, or a running answer's own Stop.
  public var columns: TranscriptColumns?
  /// The merged response on the shown answer, above its columns.
  public var merged: TranscriptMerged?

  /// Whether the bar offers Regenerate (Retry on an error answer).
  public var regenerate: RegenerateOffer {
    guard let state = (bar.inline + bar.more).first(where: { $0.action == .regenerate || $0.action == .retry })
    else { return .hidden }
    return .offered(enabled: state.enabled, retry: state.action == .retry)
  }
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
    /// The reads sent before this answer started: a read no newer says
    /// nothing of how it ends.
    public var since = 0
    public var model: String?
    public var blocks: [MessageBlockDto]?
    public var text: String?
    /// The answer's text from its end (`turn.completed`, or what had
    /// streamed when it failed), never from its last frame.
    public var finalText: String?
    public var ended = false
    public var failure: String?
  }

  public private(set) var status: Status = .starting {
    didSet { if status != .starting, status != .loading { readSettled() } }
  }
  /// Waiting for the chat followed to be read, or for its read to fail.
  private var readWaiters: [CheckedContinuation<Void, Never>] = []
  /// The chat followed; nil for a new chat.
  public private(set) var chatId: String?
  public private(set) var rows: [TranscriptRow] = []
  public private(set) var live: [String: Live] = [:]
  /// Told when rows come or go, or the chat changes.
  public var onRows: (() -> Void)?
  /// Told when a live answer's content changed, by its id: only its row.
  public var onLive: ((String) -> Void)?
  public var onMilestone: ((Milestone) -> Void)?

  let client: ScreenHostClient
  private let namesModels: Bool
  private let unnamedTool: String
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
  /// Answers stored among another's versions under ids of their own (a
  /// Compare Models column), with that answer's id: no row of their own.
  private var columnOwner: [String: String] = [:]
  /// The version each answer shows, by message id: an index into its
  /// versions, or -1 (absent) for the message itself. Chosen here, as
  /// Flutter's pager does, without asking the server.
  private(set) var activeVersions: [String: Int] = [:]
  /// A Compare Models run's answers: rows of their own until stored as columns.
  private var inRun: Set<String> = []
  /// Merges by message id: running, or ended (at the read count) and not read back.
  private var merges: [String: (progress: MergeProgress, since: Int)] = [:]
  /// A merge ended without one, by its reason (`MergeProgress.error`).
  public var onMergeFailed: ((String) -> Void)?
  /// The chat is another's (shared) or another app's: no follow-up is
  /// offered.
  public private(set) var readOnly = false
  /// A Hermes Bot Chat's bot, whose title every answer shows.
  private var botTitle: String?
  /// What the chat's menu is built from, as the last read gave it: nil on a
  /// new chat and until the chat is read.
  public private(set) var chatFacts: ChatMenuFacts?
  /// The account's models, for answers' names, and the chat they were
  /// asked for.
  private var models: ModelList?
  private var modelsChat: String?
  private var askingModels = false
  /// The models changed, or the chat moved, while a lookup was out.
  private var askModelsAgain = false
  /// Older messages remain before the first row (Hermes).
  public var olderRemain: Bool { hasOlder }
  /// Answers in the chat can be regenerated: not a coding agent's chat
  /// (the app says).
  public var regenerates = true {
    didSet { if regenerates != oldValue { rebuild() } }
  }
  /// What the app says about acting on the chat's messages.
  public var messageFacts = MessageFacts() {
    didSet { if messageFacts != oldValue { rebuild() } }
  }
  /// A question sent from this page: drawn from the tap until the stored
  /// copy holds it; refused, drawn as not sent until the next send or
  /// another chat.
  private struct Sent {
    var id: String
    var text: String
    /// The files it took from the app's tray, drawn with it.
    var files: [ChatFileDto] = []
    var userMessageId: String?
    /// The chat the send made or went to, once it was accepted, and every
    /// id that chat has gone by since.
    var chats: Set<String> = []
    /// A new chat opened while the send was out, before it was accepted:
    /// its question is kept there only if the send turns out to have made
    /// it (`chats`, or the chat's first read: `owner(of:)`). Drawn there
    /// meanwhile, as the chat the send made would show it, unless its read
    /// failed.
    var opened: Set<String> = []
    var refused: NotSent?
    /// The questions stored before it went: a new one with its words is
    /// this one, before its id is known.
    var before: Set<String>
    /// The question sent before it, the page's again if this leaves no row.
    var previous: String?
  }
  private var sent: Sent?
  /// A first send refused while the chat that opened meanwhile could not
  /// be read (`RefusalHeldAside`): kept, undrawn, until that chat reads as
  /// its own or as another's, or a new chat shows again.
  private var heldAside: (question: Sent, reason: NotSent, typed: String?)?
  private var sends = 0
  /// The id of the question sent from this page while it is drawn, its own
  /// once the stored copy has it.
  public private(set) var sentQuestionId: String?
  /// Changes when the model shows another conversation; not when the one
  /// shown gets an id (a new chat's first send, a server id, a Hermes
  /// session moving).
  public private(set) var conversation = 0
  /// A reply runs in the chat, by the core's rule (`isChatStreamingProvider`:
  /// the replies after the last question), or an answer streams here.
  public private(set) var answering = false {
    didSet { if answering != oldValue { onAnswering?(answering) } }
  }
  public var onAnswering: ((Bool) -> Void)?
  /// A subscribe naming the chat followed now has gone out.
  public var onSubscribed: (() -> Void)?
  /// A refusal held aside turned out to be the chat's own (or a new chat
  /// shows again): the text to put back into the field, and the chat (nil:
  /// a new chat) whose field it goes into.
  public var onTextBack: ((String, String?) -> Void)?
  /// Each grouped response's members by row id, and where the grouping
  /// placed each: a live frame of one member merges the group again.
  private var groups: [String: [String]] = [:]
  private var placementsById: [String: TranscriptGrouping.Placement] = [:]
  /// Numbers "Show earlier" requests: only the newest, for the chat still
  /// followed, ends the loading.
  private var olderRequest = 0
  /// Reads applied, so a reset page an applied read has overtaken is
  /// dropped.
  private var readsApplied = 0
  /// Reads sent so far, numbering each.
  private var readsSent = 0
  public private(set) var loadingOlder = false {
    didSet { if loadingOlder != oldValue { onOlderLoading?(loadingOlder) } }
  }
  /// Told when a "Show earlier" request starts and when it ends, after any
  /// rows it brought.
  public var onOlderLoading: ((Bool) -> Void)?
  private static let tries = 3

  /// `namesModels` asks the account's models for each chat, so an answer's
  /// header names its model as the picker does (the chat page); without it
  /// the header shows the name the answer kept, or its id.
  /// `unnamedTool` is the word a Hermes tool without a name goes by.
  public init(
    client: ScreenHostClient,
    namesModels: Bool = false,
    unnamedTool: String = "tool",
    retryDelay: Duration = .milliseconds(500),
    foldDelay: Duration = .milliseconds(300),
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.namesModels = namesModels
    self.unnamedTool = unnamedTool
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
    readSettled()
    token = nil
    forget()
    sent = nil
    heldAside = nil
    sentQuestionId = nil
    conversation += 1
    stored = []
    rows = []
    rowIndex = [:]
    revision += 1
    chatId = nil
    await subscribe(upTo: wantSubscription())
  }

  /// Sends `text` in the app's open chat, as the app's composer would. The
  /// question shows at once; refused, it shows as not sent, and the error
  /// says why. `typed` is the field's text when it was sent, for a refusal
  /// held aside to give back (`onTextBack`); such a refusal throws
  /// `RefusalHeldAside`.
  @discardableResult
  /// `shownTray` names what the message takes from the app composer's tray,
  /// as the page showed it (`ComposerRules.shownTray`); `files` are those
  /// files, drawn with the question; `followUp` sends a follow-up, `compare` a comparison's models.
  public func send(
    _ text: String, typed: String? = nil, files: [ChatFileDto] = [], shownTray: [String]? = nil,
    followUp: Bool = false, compare: [String] = [], agreed: String? = nil
  ) async throws -> SendTurnAccepted {
    sends += 1
    let id = "sent/\(sends)"
    let before = Set(stored.filter { $0.role == "user" }.map(\.id))
    sent = Sent(id: id, text: text, files: files, before: before, previous: sentQuestionId)
    rebuild()
    do {
      let turn = SendTurn(
        chatId: chatId, text: text, compareModels: compare, openChat: true, shownTray: shownTray, followUp: followUp,
        earlierMessages: agreed)
      let accepted = try await client.call(Methods.TurnsSend.self, turn)
      if sent?.id == id {
        sent?.userMessageId = accepted.userMessageId
        sent?.chats.insert(accepted.chatId)
        // A chat opened meanwhile that this send did not make: the question
        // was never that chat's, which opens as itself.
        if let sent, !sent.opened.isEmpty, sent.opened.isDisjoint(with: sent.chats) {
          self.sent = nil
          sentQuestionId = nil
          conversation += 1
        }
        rebuild()
      }
      return accepted
    } catch {
      // Refused with a chat opened meanwhile: whose chat that is shows once
      // it is read, so the answer waits for the read.
      if let held = sent, held.id == id, !held.opened.isEmpty { await untilRead() }
      guard let held = sent, held.id == id else { throw error }
      let reason = NotSent(error)
      switch held.opened.isEmpty ? .send : owner(of: held) {
      case .another:
        // Refused with a chat opened meanwhile that it did not make: the
        // question was never that chat's, nor is its text.
        sent = nil
        sentQuestionId = nil
        conversation += 1
      case .unknown where reason != .chatClosed:
        // That chat could not be read: neither its field nor its rows take
        // the question until it can.
        sent = nil
        sentQuestionId = nil
        heldAside = (held, reason, typed)
        rebuild()
        throw RefusalHeldAside(error)
      case .unknown, .send:
        refuse(reason)
      }
      rebuild()
      throw error
    }
  }

  /// The question sent from here was refused in its own chat.
  private func refuse(_ reason: NotSent) {
    switch reason {
    // Another chat's, the standard page takes it, stopped before it went,
    // or one the page says or asks about: not a row of this chat.
    case .chatClosed, .composerHolds, .stopped, .comparison, .earlierMessages:
      sentQuestionId = sent?.previous
      sent = nil
    case let reason: sent?.refused = reason
    }
  }

  /// The app says nothing runs in the chat: an answer still drawn as
  /// running here (one stopped before it showed anything sends no end) is
  /// read again from the stored copy, which says how it ended.
  public func appIsIdle() {
    guard live.values.contains(where: { !$0.ended }) else { return }
    read(.turnEnd)
  }

  /// Stops what the chat is answering, as the app's Stop does.
  public func stopAnswering() async throws {
    guard let chatId else { return }
    _ = try await client.call(Methods.TurnsStop.self, StopTurn(chatId: chatId))
  }

  /// What a message's Copy, Share and Read aloud name: a question, the
  /// version shown in an answer's place, or a response's answers in order.
  /// Nil for a row the app's transcript does not hold by its id (a
  /// question on its way): an answer just finished is the app's already.
  public func messageRef(of rowId: String) -> MessageCopyRef? {
    guard let chatId, let row = rows.first(where: { $0.id == rowId }), !Self.isSent(rowId) else { return nil }
    if row.kind == .question { return MessageCopyRef(chatId: chatId, messageIds: [rowId]) }
    if let version = row.version { return MessageCopyRef(chatId: chatId, messageIds: [rowId], version: version) }
    return MessageCopyRef(chatId: chatId, messageIds: row.group.isEmpty ? [rowId] : row.group)
  }

  /// The text Copy and Share give for the row `rowId`: a question's words
  /// as typed, an answer's (a response's, the version shown) cleaned as the
  /// app's clipboard takes them.
  public func copyText(of rowId: String) async throws -> String {
    guard let ref = messageRef(of: rowId) else {
      // A question still on its way: its words as typed.
      if let row = rows.first(where: { $0.id == rowId }), row.kind == .question { return row.text }
      throw RpcError(code: .notFound, debugMessage: "no message under that id")
    }
    return try await client.call(Methods.MessagesCopyText.self, ref).text
  }

  /// A question sent from this page before the app's transcript names it.
  static func isSent(_ rowId: String) -> Bool { rowId.hasPrefix("sent/") }

  /// What Delete on the row `rowId` takes now: a question with its
  /// answers, a response whole, whichever version shows.
  public func deleteTarget(of rowId: String) throws -> DeleteMessages {
    guard let chatId, let row = rows.first(where: { $0.id == rowId }), !Self.isSent(rowId)
    else { throw RpcError(code: .notFound, debugMessage: "no message under that id") }
    let ids = row.kind == .answer && !row.group.isEmpty ? row.group : [rowId]
    return DeleteMessages(chatId: chatId, messageIds: ids)
  }

  /// How many messages deleting `target` removes, for its confirmation.
  public func deleteCount(_ target: DeleteMessages) async throws -> Int {
    var dryRun = target
    dryRun.dryRun = true
    return try await client.call(Methods.MessagesDelete.self, dryRun).count
  }

  /// Deletes `target`, the one confirmed for the row `rowId`. When what
  /// Delete on that row takes has changed since (an earlier answer joined
  /// its response), nothing is deleted: `DeleteTargetChanged`, and the page
  /// asks again. The chat changes on the host, which says so.
  public func delete(_ target: DeleteMessages, of rowId: String) async throws {
    var confirmed = target
    confirmed.dryRun = false
    guard (try? deleteTarget(of: rowId)) == confirmed else { throw DeleteTargetChanged() }
    _ = try await client.call(Methods.MessagesDelete.self, confirmed)
  }

  /// Sends the question `messageId` again as `text`, as the app's own edit
  /// does: the answers after it go, and the new text is answered.
  public func edit(_ messageId: String, text: String) async throws {
    guard let chatId else { throw RpcError(code: .notFound, debugMessage: "no chat open") }
    _ = try await client.call(
      Methods.TurnsEdit.self,
      EditTurn(chatId: chatId, messageId: messageId, text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
  }

  /// Opens the chat again after its first read failed.
  public func retry() async {
    guard case .failed = status else { return }
    status = .loading
    onRows?()
    await follow()
  }

  /// Shows the answer's previous (`step` -1) or next (+1) version along its
  /// pager.
  public func showVersion(of id: String, step: Int) {
    guard let message = stored.first(where: { $0.id == id }) else { return }
    let active = activeVersions[id] ?? -1
    let indices = TranscriptRules.pagerIndices(
      messageId: message.id, slot: message.slot,
      versions: message.versions.map { ($0.id, $0.slot) }, active: active)
    let position = TranscriptRules.pagerPosition(indices, active: active) + step
    guard indices.indices.contains(position) else { return }
    activeVersions[id] = indices[position] < 0 ? nil : indices[position]
    rebuild()
  }

  /// Shows the Compare Models column whose answer is `answerId`.
  public func showColumn(of id: String, answer answerId: String) {
    guard let message = stored.first(where: { $0.id == id }) else { return }
    let version = message.versions.firstIndex { $0.id == answerId }
    guard version != nil || answerId == id, activeVersions[id] != version else { return }
    activeVersions[id] = version
    rebuild()
  }

  /// Fetches the page of messages before the first (a Hermes chat's "Show
  /// earlier"). Throws when it could not.
  public func loadOlder() async throws {
    guard hasOlder, !loadingOlder, let id = chatId else { return }
    let asked = revision
    let readAt = readsApplied
    olderRequest += 1
    let request = olderRequest
    loadingOlder = true
    defer { if request == olderRequest { loadingOlder = false } }
    let page: ChatOlderResult
    do {
      page = try await client.call(Methods.ChatsLoadOlder.self, ChatRef(id: id))
    } catch {
      // Another chat's request: its failure is not this chat's.
      guard asked == revision, !stopped, id == chatId else { return }
      throw error
    }
    guard asked == revision, !stopped, id == chatId else { return }
    let older = page.messages.filter(Self.drawn)
    if page.reset {
      // A newer read has the chat as it is now; this reset is older. The
      // next read sets the paging again.
      guard readsApplied == readAt else {
        read(.changed)
        return
      }
      stored = older
    } else {
      stored = Self.joined(older, before: stored)
    }
    hasOlder = page.hasOlder
    rebuild()
  }

  /// Asks the account's models for the chat followed, to name its answers.
  /// One lookup is out at a time; the chat counts as looked up only once
  /// one has answered for it, so a failed or dropped one is asked again on
  /// the next read.
  private func askModels() {
    guard let id = chatId else { return }
    guard !askingModels else {
      askModelsAgain = true
      return
    }
    askingModels = true
    let asked = revision
    Task {
      let list = try? await client.call(Methods.ModelsList.self, ModelListQuery(chatId: id))
      askingModels = false
      if let list, asked == revision, !stopped, id == chatId {
        models = list
        // A newer change is queued: the chat is looked up only once that
        // one answers.
        if !askModelsAgain { modelsChat = id }
        rebuild()
      }
      if askModelsAgain {
        askModelsAgain = false
        if namesModels, !stopped, chatId != nil { askModels() }
      }
    }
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
          forgetSent(movingTo: chatId)
          forget()
          stored = []
          activeVersions = [:]
          models = nil
          modelsChat = nil
          botTitle = nil
          hasOlder = false
          olderRequest += 1
          loadingOlder = false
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
    forgetSent(movingTo: chatId)
    forget()
    stored = []
    activeVersions = [:]
    models = nil
    modelsChat = nil
    botTitle = nil
    chatFacts = nil
    hasOlder = false
    olderRequest += 1
    loadingOlder = false
    self.chatId = chatId
    status = chatId == nil ? .newChat : .loading
    rebuild()
    readAfterSubscribing = .open
    let want = wantSubscription()
    Task { await self.subscribe(upTo: want) }
  }

  private enum Owner { case send, another, unknown }

  /// Whose the chat followed is, for `question` sent from a new chat before
  /// that chat opened, when the send has not named its chat: the chat the
  /// send made holds at most that question and the answers after it; any
  /// other holds its own messages. A chat not read yet, or whose read
  /// failed, cannot be told.
  private func owner(of question: Sent) -> Owner {
    guard status == .ready else { return .unknown }
    if hasOlder { return .another }
    let words = question.text.trimmingCharacters(in: .whitespacesAndNewlines)
    var asked = false
    for message in stored {
      if message.role == "user" {
        guard !asked, message.content.trimmingCharacters(in: .whitespacesAndNewlines) == words
        else { return .another }
        asked = true
      } else if !asked {
        return .another
      }
    }
    return .send
  }

  /// The question waits for the chat followed to say whose it is: a new
  /// chat's first send, not answered yet, and this chat opened meanwhile.
  private func onTrial(_ question: Sent) -> Bool {
    guard let chatId else { return false }
    return question.chats.isEmpty && question.refused == nil && question.opened.contains(chatId)
  }

  /// The chat followed has been read: a question waiting for it to say
  /// whose it is learns it now.
  private func decideOwner() {
    if let held = sent, onTrial(held), owner(of: held) == .another {
      sent = nil
      sentQuestionId = nil
      conversation += 1
    }
    guard let aside = heldAside, let chatId, aside.question.opened.contains(chatId) else { return }
    switch owner(of: aside.question) {
    case .unknown: break
    case .another:
      heldAside = nil
      conversation += 1
    case .send: giveBack(in: chatId)
    }
  }

  /// The refusal held aside is the chat `chatId`'s (nil: the new chat it
  /// was typed in, shown again): shown there as not sent, and its text
  /// given back for that chat's field.
  private func giveBack(in chatId: String?) {
    guard let aside = heldAside else { return }
    heldAside = nil
    if sent == nil {
      sent = aside.question
      sent?.opened = []
      refuse(aside.reason)
    }
    if let text = SendRecovery.textBack(
      aside.reason, typed: aside.typed, words: aside.question.text, sameConversation: true)
    {
      onTextBack?(text, chatId)
    }
  }

  /// Returns once the chat followed has been read, its read has failed, or
  /// the model has stopped.
  private func untilRead() async {
    guard !stopped, status == .starting || status == .loading else { return }
    await withCheckedContinuation { readWaiters.append($0) }
  }

  private func readSettled() {
    let waiters = readWaiters
    readWaiters = []
    waiters.forEach { $0.resume() }
  }

  /// The question sent from here belongs to the chat it was sent in: gone
  /// with it, except when a new chat it made opens under its id.
  private func forgetSent(movingTo next: String?) {
    // From a new chat to the one its first send made: the same conversation.
    // Before the send is answered that cannot be told from another chat
    // opened meanwhile, so the question stays on trial until it is.
    if let held = sent, self.chatId == nil, let next, held.refused == nil {
      if held.chats.contains(next) { return }
      if held.chats.isEmpty {
        sent?.opened.insert(next)
        return
      }
    }
    sent = nil
    sentQuestionId = nil
    conversation += 1
    // A refusal held aside goes back into the new chat it was typed in; a
    // chat it opened in is told at its read; any other leaves it waiting.
    if heldAside != nil, next == nil { giveBack(in: nil) }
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
    onSubscribed?()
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
  /// answer is drawn from its frames. Not while another waits in the offline
  /// queue: the change can be that one's, cancelled or sent.
  private func read(_ reason: ReadReason) {
    guard chatId != nil, !stopped else { return }
    if !pendingReasons.contains(reason) { pendingReasons.append(reason) }
    if reason == .changed, live.values.contains(where: { !$0.ended }), !stored.contains(where: { $0.queued != nil }) {
      return
    }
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
        readsSent += 1
        let number = readsSent
        do {
          let result = try await client.call(Methods.ChatsGet.self, ChatRef(id: id))
          // A reply for an id the chat no longer has (it got its server id
          // meanwhile) may be empty: the read under the new id replaces it.
          guard asked == revision, !stopped, id == chatId else { continue }
          apply(result.chat, read: number)
        } catch {
          guard asked == revision, !stopped, id == chatId, stored.isEmpty else { continue }
          status = .failed((error as? RpcError)?.code ?? .internal)
          // A question on trial leaves a chat that could not be read.
          rebuild()
        }
      } while readAgain && !stopped
      reading = false
    }
  }

  /// Messages the transcript keeps: the user's and the answers. One the
  /// core hides stays known (frames may still name it) and draws no row.
  static func drawn(_ message: ChatMessageDto) -> Bool {
    message.role == "user" || message.role == "assistant"
  }

  private func apply(_ detail: ChatDetail?, read number: Int) {
    stored = detail?.messages.filter(Self.drawn) ?? []
    readsApplied += 1
    hasOlder = detail?.hasOlder ?? false
    readOnly = detail?.readOnly ?? false
    botTitle = detail?.hermes?.bot?.title
    chatFacts = detail.map(ChatMenuFacts.init)
    if namesModels, let id = chatId, modelsChat != id { askModels() }
    // An answer the stored copy holds finished is drawn from it: ended, or
    // not (a turn stopped before it showed anything sends the page no end;
    // the app's own transcript, which this copy is, says it is done).
    // Only a read sent after the answer started: an older one (a Direct
    // regeneration keeps the answer's id) holds the answer it replaces.
    // So does a column stored among another's versions; not a version under
    // the answer's own id, which is the answer a Direct regeneration replaces.
    let top = Set(stored.map(\.id))
    columnOwner = [:]
    for m in stored { for v in m.versions where !top.contains(v.id) { columnOwner[v.id] = m.id } }
    let finished = stored.map { ($0.id, $0.streaming) }
      + stored.flatMap(\.versions).filter { columnOwner[$0.id] != nil }.map { ($0.id, $0.streaming) }
    for (id, streaming) in finished where !streaming {
      guard let answer = live[id], number > answer.since else { continue }
      if !answer.ended { frames.forget([id]) }
      live[id] = nil
    }
    merges = merges.filter { $0.value.progress.running || number <= $0.value.since }
    status = .ready
    decideOwner()
    onMilestone?(.fetched(messages: detail?.messages.count ?? 0))
    rebuild()
  }

  private func forget() {
    pendingReasons = []
    frames.removeAll()
    awaitingReset = []
    live = [:]
    liveOrder = []
    inRun = []
    merges = [:]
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
      live[e.messageId] = Live(since: readsSent, model: e.model)
      if !e.companionIds.isEmpty { inRun.formUnion([e.messageId] + e.companionIds) }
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
      live[e.messageId, default: Live(since: readsSent)].text = frames.text(e.messageId)
      changed(e.messageId)
    case .turnBlocks(let e) where e.chatId == chatId:
      guard took(frames.apply(e), e.messageId) else { return }
      live[e.messageId, default: Live(since: readsSent)].blocks = frames.blocks(e.messageId)
      changed(e.messageId)
    case .turnCompleted(let e) where e.chatId == chatId:
      end(e.messageId) {
        $0.failure = nil
        $0.finalText = e.text
      }
    case .turnFailed(let e) where e.chatId == chatId:
      end(e.messageId) {
        $0.failure = e.code
        $0.finalText = e.partialText
        if $0.text == nil { $0.text = e.partialText }
      }
    // Unscoped: a fallback for a lost end. A held answer is gone; the
    // stored copy shows the question waiting, or a queued answer waiting.
    case .turnFinished(let e) where e.chatId == chatId:
      if e.held || e.queued {
        live[e.messageId] = nil
        rebuild()
        read(.turnEnd)
      } else if live[e.messageId]?.ended == false {
        end(e.messageId) { if !e.ok { $0.failure = e.code ?? "failed" } }
      }
    // Its words so far redraw its row alone; its start and end, every bar.
    case .messagesMerge(let e) where e.chatId == chatId:
      let going = merges[e.messageId]?.progress
      merges[e.messageId] = e.error == nil ? (e, readsSent) : nil
      if let error = e.error, !e.running { onMergeFailed?(error) }
      if going?.running == true, e.running, going?.targetId == e.targetId, let index = rowIndex[e.messageId],
        let message = stored.first(where: { $0.id == e.messageId })
      {
        rows[index].merged = TranscriptCompare.merged(message, version: activeVersions[e.messageId], merge: e)
        onLive?(e.messageId)
      } else {
        rebuild()
      }
    case .chatsChanged(let e) where e.chatId == nil || e.chatId == chatId:
      read(.changed)
    case .chatsOpenChanged(let open):
      move(to: open.chatId)
    case .modelsChanged where namesModels && chatId != nil && status == .ready:
      modelsChat = nil
      askModels()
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
      if sent?.chats.contains(remap.fromId) == true { sent?.chats.insert(remap.toId) }
      if sent?.opened.contains(remap.fromId) == true { sent?.opened.insert(remap.toId) }
      if heldAside?.question.opened.contains(remap.fromId) == true {
        heldAside?.question.opened.insert(remap.toId)
      }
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
    var answer = live[id] ?? Live(since: readsSent)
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
    answering = Self.answering(stored, live: live)
    if first { onMilestone?(.ended(id)) }
    // Drawn again whole: its bar and every bar's Regenerate change with it.
    if !liveOrder.contains(id) { liveOrder.append(id) }
    rebuild()
    onLive?(id)
    read(.turnEnd)
  }

  /// A live answer's content changed: its row alone, or every row when it
  /// has none yet.
  private func changed(_ id: String) {
    // A folded column draws in its answer's row, only while it is shown.
    if let owner = columnOwner[id] {
      let message = stored.first { $0.id == owner }
      if message.map({ TranscriptCompare.shownId($0, version: activeVersions[owner]) }) == id { rebuild() }
      return
    }
    guard let index = rowIndex[id], live[id] != nil else {
      if !liveOrder.contains(id) { liveOrder.append(id) }
      rebuild()
      onLive?(id)
      return
    }
    // A member of a grouped response: the group's tool lines merge on its
    // first row, so the whole group is drawn again from what it holds.
    if let members = groups[id], members.count > 1 {
      let group = members.compactMap { member in rowIndex[member].map { (id: member, at: $0) } }
      let before = group.map { rows[$0.at] }
      for member in group { refresh(member.id, at: member.at) }
      var memberRows = group.map { rows[$0.at] }
      let placements = group.map {
        placementsById[$0.id] ?? .init(header: false, bar: false, group: [])
      }
      mergeHermesTools(&memberRows, placements, Array(memberRows.indices))
      for (offset, member) in group.enumerated() { rows[member.at] = memberRows[offset] }
      // Every other member that changed redraws, then the frame's own row.
      for (offset, member) in group.enumerated()
      where member.id != id && rows[member.at] != before[offset] {
        onLive?(member.id)
      }
      onLive?(id)
      return
    }
    refresh(id, at: index)
    onLive?(id)
  }

  /// An answer's row drawn again from what is stored and what streams,
  /// keeping where the grouping placed it.
  private func refresh(_ id: String, at index: Int) {
    let message = stored.first { $0.id == id }
    let fresh = message.map(shownRow) ?? answerRow(id, shown: nil, live: live[id])
    rows[index].parts = fresh.parts + (message.map(Self.asides) ?? [])
    // Showing one of its stored versions, the row is not live.
    rows[index].live = fresh.live
    rows[index].finished = fresh.finished
    rows[index].text = fresh.text
    rows[index].sources = fresh.sources
  }

  // MARK: Rows

  private func rebuild() {
    var built: [TranscriptRow] = []
    var names: [String?] = []
    var groupRows: [TranscriptGrouping.Row] = []
    var storedIds = Set<String>()
    // A hidden answer draws no row but still counts in the core's rule
    // (`row_layout.json`): skipped for grouping, a row below for follow-ups.
    var hiddenIds = Set<String>()
    var suggestions: [[String]] = []
    // Stop This Response, where the chat offers it (the core's rule).
    let stops = chatFacts?.abilities.stopAnswer == true && !readOnly
    for message in stored {
      storedIds.insert(message.id)
      if TranscriptRules.hidden(message) {
        guard message.role != "user" else { continue }
        hiddenIds.insert(message.id)
        built.append(
          TranscriptRow(id: message.id, kind: .answer, parts: [], header: nil, ownsBar: false, live: false))
        names.append(nil)
        suggestions.append([])
        groupRows.append(.init(isUser: false, isSkipped: true, displayModelName: nil))
        continue
      }
      if message.role == "user" {
        // A message of files alone has no bubble, only its files.
        let filesAlone =
          message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && !(message.files ?? []).isEmpty
        let written = ServerWrittenRows.parts(message)
        let serverWrote = written != nil || message.serverWritten != nil
        var row = TranscriptRow(
          id: message.id, kind: .question, parts: written ?? (filesAlone ? [] : [.plain(message.content)]),
          header: nil, ownsBar: false, live: false)
        row.files = message.files
        row.held = message.held
        row.contextSummary = Self.contextSummary(message)
        row.text = message.content
        // The server's message offers nothing, as its web client offers nothing, rows or none.
        row.menu = serverWrote ? [] : QuestionMenu.actions(
          editing: messageFacts.editing == message.id, readOnly: readOnly, allowsEdit: regenerates,
          deletable: messageFacts.deletes)
        built.append(row)
        names.append(nil)
        suggestions.append([])
        groupRows.append(.init(isUser: !serverWrote, isSkipped: serverWrote, displayModelName: nil, isQuestion: true))
        continue
      }
      let shown = Shown(message, version: activeVersions[message.id])
      var row = shownRow(message)
      row.parts += Self.asides(message)
      row.usage = shown.usage
      row.contextSummary = Self.contextSummary(message)
      row.version = shown.isVersion ? activeVersions[message.id] : nil
      row.columns = TranscriptCompare.columns(
        message, id: message.id, version: row.version, running: !row.finished, inRun: inRun.contains(message.id),
        cutShort: cutShort, stops: stops, name: { self.name($0, $1) })
      row.merged = TranscriptCompare.merged(message, version: row.version, merge: merges[message.id]?.progress)
      if !message.versions.isEmpty {
        let active = activeVersions[message.id] ?? -1
        let indices = TranscriptRules.pagerIndices(
          messageId: message.id, slot: message.slot,
          versions: message.versions.map { ($0.id, $0.slot) }, active: active)
        if indices.count > 1 {
          row.pager = .init(
            position: TranscriptRules.pagerPosition(indices, active: active), count: indices.count)
        }
      }
      built.append(row)
      suggestions.append(shown.followUps)
      let name = name(shown.model, shown.modelName)
      names.append(name)
      groupRows.append(
        .init(isUser: false, hasVersions: !message.versions.isEmpty, displayModelName: name))
    }
    // A question waiting for the chat to say whose it is shows there, as in
    // the chat the send made, until a read says otherwise; not in a chat
    // that could not be read, which may be another's.
    if let question = sent, onTrial(question), case .failed = status {
      sentQuestionId = nil
    } else if let question = sent {
      let stored = stored.contains { message in
        message.role == "user"
          && (message.id == question.userMessageId
            || (question.userMessageId == nil && !question.before.contains(message.id)
              && message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                == question.text.trimmingCharacters(in: .whitespacesAndNewlines)))
      }
      if stored {
        sentQuestionId =
          question.userMessageId
          ?? self.stored.last { $0.role == "user" && !question.before.contains($0.id) }?.id
        sent = nil
      } else {
        // A message of files alone has no bubble, only its files.
        let words = question.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var row = TranscriptRow(
          id: question.id, kind: .question,
          parts: words.isEmpty && !question.files.isEmpty ? [] : [.plain(question.text)], header: nil,
          ownsBar: false, live: false)
        row.text = question.text
        row.files = question.files
        row.notSent = question.refused
        // Not stored: nothing to edit or delete by.
        row.menu = [.copy]
        built.append(row)
        names.append(nil)
        suggestions.append([])
        groupRows.append(.init(isUser: true, displayModelName: nil))
        sentQuestionId = question.id
      }
    }
    for id in liveOrder where !storedIds.contains(id) && columnOwner[id] == nil {
      guard let answer = live[id] else { continue }
      var row = answerRow(id, shown: nil, live: answer)
      row.columns = TranscriptCompare.columns(
        nil, id: id, version: nil, running: !row.finished, inRun: inRun.contains(id), stops: stops, name: { _, _ in nil })
      built.append(row)
      suggestions.append([])
      let name = name(answer.model, nil)
      names.append(name)
      groupRows.append(.init(isUser: false, displayModelName: name))
    }
    let placements = TranscriptGrouping.resolve(groupRows, followsUnloadedRows: hasOlder)
    answering = Self.answering(stored, live: live)
    // One still to come keeps the chat's earlier answers as they are.
    let chatStreaming = Self.owed(stored, live: live, writing: toldAnswering)
    groups = [:]
    placementsById = [:]
    for index in built.indices where built[index].kind == .answer && !hiddenIds.contains(built[index].id) {
      let placement = placements[index]
      built[index].ownsBar = placement.bar
      placementsById[built[index].id] = placement
      if placement.header { built[index].header = names[index] ?? "" }
      if placement.bar {
        built[index].group = placement.group.map { built[$0].id }
        for member in placement.group { groups[built[member].id] = built[index].group }
        let row = built[index]
        // The answer drawn: its stored copy (the version shown), else the
        // live one, which names its model from its start.
        let message = stored.first { $0.id == row.id }
        let model = message.flatMap { Shown($0, version: activeVersions[row.id]).model } ?? live[row.id]?.model
        let merge =
          message.map {
            TranscriptCompare.mergeFacts(
              $0, version: row.version, merge: merges[row.id]?.progress,
              allowed: chatFacts?.abilities.merge == true && !readOnly)
          } ?? (offered: false, running: false)
        // What Share takes: the version shown, else the whole response.
        let shared =
          row.version != nil ? row.text : placement.group.map { built[$0].text }.joined(separator: "\n\n")
        let reading = messageFacts.readAloudMessageId == row.id
        var facts = FooterFacts(
          responseCompleted: row.finished, uiStreaming: !row.finished,
          chatStreaming: chatStreaming, readOnly: readOnly,
          // `turns.regenerate` names the transcript's message: another
          // column's answer is not this page's to redo.
          allowsRegenerate: RegenerateOffer.allows(chatRegenerates: regenerates, answerModel: model)
            && row.columns.map { $0.columns.isEmpty || $0.columns[$0.shown].answerId == row.id } ?? true,
          regenerateAvailable: !readOnly, deleteAvailable: messageFacts.deletes,
          hasError: row.parts.contains { if case .block(let b) = $0 { b.kind == .error } else { false } },
          // The response reads as one, as Copy takes it: its text may be
          // on an earlier row than the one with the bar.
          hasText: !shared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          textLooksLikeError: TranscriptRules.contentLooksLikeError(row.text),
          ttsAvailable: messageFacts.readAloudUsable, ttsActiveHere: reading,
          ttsPlaying: reading && [.preparing, .speaking].contains(messageFacts.readAloud),
          mergeRunningHere: merge.running, canMerge: merge.offered,
          hasUsageReport: row.usage != nil, previewingVersion: row.version != nil,
          hasShareableText: !shared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Self.offerHistory(
          &facts, message, version: row.version, idle: !chatStreaming && !merges.values.contains { $0.progress.running })
        // The core reads the refusal for the message, never for a version.
        built[index].bar = BarActions.choose(
          facts, preferred: messageFacts.inlineActions,
          rejectsReasoningEffort: row.version == nil && message?.retryWithoutEffort == true)
      }
      // Only the last answer can offer them.
      guard placement.followUps else { continue }
      let finished = built[index].finished
      built[index].followUps =
        TranscriptRules.followUps(
          rowShowsFollowUps: true,
          footerShown: finished && !built[index].parts.contains { if case .queued = $0 { true } else { false } },
          responseCompleted: finished, readOnly: readOnly, followUps: suggestions[index]
        ).offered
    }
    for placement in placements where placement.bar && placement.group.count > 1 {
      mergeHermesTools(&built, placements, placement.group)
    }
    if !hiddenIds.isEmpty { built.removeAll { hiddenIds.contains($0.id) } }
    rows = built
    rowIndex = Dictionary(built.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    onRows?()
  }

  private func name(_ model: String?, _ modelName: String?) -> String? {
    TranscriptRules.answerName(model: model, modelName: modelName, models: models, botTitle: botTitle)
  }

  /// One grouped response's Hermes tool lines on its first row that has
  /// one, as Flutter's page shows them (`groupHermesToolStatuses`), and the
  /// rows left with nothing drawn as nothing.
  private func mergeHermesTools(
    _ rows: inout [TranscriptRow], _ placements: [TranscriptGrouping.Placement], _ group: [Int]
  ) {
    func statusPart(_ row: TranscriptRow) -> Int? {
      row.parts.firstIndex { if case .block(let b) = $0 { b.kind == .status } else { false } }
    }
    func statusBlock(_ row: TranscriptRow) -> MessageBlockDto? {
      guard let index = statusPart(row), case .block(let block) = row.parts[index] else { return nil }
      return block
    }
    let histories = group.map { statusBlock(rows[$0])?.statuses ?? [] }
    guard
      let grouped = TranscriptRules.groupHermesToolStatuses(histories, isTool: TranscriptRules.isHermesTool)
    else { return }
    let pending = group.contains { statusBlock(rows[$0])?.pending == true }
    for (member, lines) in zip(group, grouped) {
      guard let index = statusPart(rows[member]), case .block(var block) = rows[member].parts[index]
      else { continue }
      if lines.isEmpty {
        rows[member].parts.remove(at: index)
      } else {
        let tools = lines.filter(TranscriptRules.isHermesTool)
        block.statuses = lines
        block.summary =
          tools.count > 1 ? TranscriptRules.hermesToolSummary(tools, unnamedTool: unnamedTool) : nil
        block.pending = pending
        rows[member].parts[index] = .block(block)
      }
      let row = rows[member]
      var content = ""
      var counts = (statuses: 0, files: 0, error: false, code: 0, other: 0, embeds: 0)
      for part in row.parts {
        switch part {
        case .markdown(let text), .plain(let text): content += text
        case .block(let block):
          switch block.kind {
          case .status: counts.statuses += block.statuses?.count ?? 0
          case .files: counts.files += block.files?.count ?? 0
          case .error: counts.error = true
          case .codeExecution: counts.code += 1
          case .embeds: counts.embeds += 1
          default: counts.other += 1
          }
        case .aside, .thinking, .queued: counts.other += 1
        }
      }
      if TranscriptRules.collapsesGroupedRow(
        header: placements[member].header, bar: placements[member].bar, content: content,
        statuses: counts.statuses, files: counts.files, followUps: row.followUps.count,
        error: counts.error, sources: row.sources.count, codeExecutions: counts.code,
        other: counts.other, embeds: counts.embeds)
      {
        rows[member].parts = []
      }
    }
  }

  /// A stored answer's row: a chosen column from its frames until stored finished.
  private func shownRow(_ message: ChatMessageDto) -> TranscriptRow {
    let column = TranscriptCompare.shownId(message, version: activeVersions[message.id])
    if column != message.id, let running = live[column] {
      return answerRow(message.id, shown: nil, live: running)
    }
    return answerRow(message.id, shown: Shown(message, version: activeVersions[message.id]), live: live[message.id])
  }

  /// An answer's row from what is stored (`shown`) and what streams (`live`).
  private func answerRow(_ id: String, shown: Shown?, live: Live?) -> TranscriptRow {
    // What streams is the message itself: with another version chosen,
    // that version is drawn, from what is stored.
    let answer = shown?.isVersion == true ? nil : live
    var parts: [TranscriptRow.Part]
    var streamedText = ""
    if let answer {
      parts = Self.parts(answer)
      streamedText = answer.text ?? ""
    } else {
      parts = Self.parts(shown?.blocks ?? [])
    }
    let running = answer.map { !$0.ended } ?? (shown?.streaming == true && !cutShort)
    // The core's Thinking rule applies only while the footer shows: never
    // for an answer waiting in the offline queue (`thinking_label.json`).
    if running, !(shown?.queued ?? false) {
      let blocks = answer?.blocks ?? shown?.blocks ?? []
      if TranscriptRules.showsThinking(
        content: answer == nil ? shown?.content ?? "" : "",
        hasStreamedContent: !streamedText.isEmpty,
        visibleStatuses: blocks.filter { $0.kind == .status }.reduce(0) { $0 + ($1.statuses?.count ?? 0) },
        files: blocks.filter { $0.kind == .files }.reduce(0) { $0 + ($1.files?.count ?? 0) },
        codeExecutions: blocks.filter { $0.kind == .codeExecution }.count)
      {
        parts.append(.thinking)
      }
    }
    if let failure = answer?.failure, failure != ErrorCode.cancelled.rawValue,
      !parts.contains(where: { if case .block(let b) = $0 { b.kind == .error } else { false } })
    {
      parts.append(.block(MessageBlockDto(kind: .error, error: "")))
    }
    var row = TranscriptRow(
      id: id, kind: .answer, parts: parts, header: nil, ownsBar: false, live: answer != nil)
    row.finished = !running && (answer?.ended ?? true)
    // A live answer's citations open before it is stored: its frames
    // already carry its sources.
    row.sources =
      answer?.blocks?.first { $0.kind == .sources }?.sources ?? shown?.sources ?? []
    row.text = answer.flatMap { $0.finalText ?? $0.text } ?? shown?.content ?? ""
    return row
  }

  /// From the message as a whole: its wait in the queue.
  static func asides(_ message: ChatMessageDto) -> [TranscriptRow.Part] {
    message.queued.map { [.queued($0)] } ?? []
  }

  static func contextSummary(_ message: ChatMessageDto) -> String? {
    message.contextSummary.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
  }

  static func parts(_ message: ChatMessageDto) -> [TranscriptRow.Part] {
    parts(Shown(message, version: nil).blocks)
  }

  static func parts(_ answer: Live) -> [TranscriptRow.Part] {
    if let blocks = answer.blocks { return parts(blocks) }
    return (answer.finalText ?? answer.text).map { [.markdown($0)] } ?? []
  }

  static func parts(_ blocks: [MessageBlockDto]) -> [TranscriptRow.Part] {
    blocks.compactMap { block in
      switch block.kind {
      case .text, .alert: .markdown(block.markdown ?? "")
      case .reasoning, .toolCalls, .details, .codeInterpreter, .codeExecution, .status, .error, .compaction:
        .block(block)
      case .files: (block.files ?? []).isEmpty ? nil : .block(block)
      case .changedFiles: (block.changedFiles ?? []).isEmpty ? nil : .block(block)
      case .embeds: (block.embeds ?? []).isEmpty ? nil : .block(block)
      case .pluginDrawing: nil
      // In the row, not among its parts; a kind this build does not show
      // is skipped, as the wire says.
      case .sources, .followUps, .madeArtifacts, .madeItems, .hermesShown, .unknown: nil
      }
    }
  }
}
