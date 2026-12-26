import ConduitProtocol
import Foundation

/// The messages queued behind the answer running in the chat the page
/// shows (`queue.*`), and the words handed to a Hermes Desktop turn
/// (`turns.steer`). The state is the core's (`QueueState`): read once the
/// page's subscription names the chat, then taken from `queue.changed`.
///
/// Every call is for the page's owner when it began: the transcript's
/// conversation and the account. A reply once the page shows another
/// conversation or account changes nothing, and a second press while a call
/// for the same thing is out sends nothing.
@MainActor
public final class ChatQueueModel {
  /// What a call acts for.
  public struct Owner: Equatable, Sendable {
    public var conversation: Int
    public var accounts: Int
  }

  public enum AddOutcome: Equatable, Sendable {
    /// Queued; the first message queued in the app's life says how long
    /// queued messages are kept.
    case queued(firstInSession: Bool)
    case refused(NotSent)
    /// Not sent, or answered once the page had moved on.
    case ignored
  }

  public enum SteerOutcome: Equatable, Sendable {
    case done
    /// Hermes did not say whether the turn saw it: the words come back and
    /// are not sent again.
    case uncertain
    case refused
    case ignored
  }

  public enum Outcome: Equatable, Sendable {
    case done
    /// The message started sending, or is gone.
    case conflict
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
    /// To be asked before the messages go.
    case ask(EarlierMessages)
    /// The account may not have the chat they wait in.
    case cannotGoOn
    case ignored

    public var refusal: AlwaysRefusal? {
      if case .refused(let refusal) = self { refusal } else { nil }
    }

    /// The call did not reach the services: it is said, and Undo stays.
    public var isFailure: Bool { self == .failed || self == .cannotGoOn || refusal != nil }
  }

  public enum SendNowOutcome: Equatable, Sendable {
    case admitted
    case waitingForUpload
    case stopFailed
    case sendFailed
    /// Nothing to stop or send any more: nothing to say.
    case nothing
    case failed
    case refused(AlwaysRefusal)
    case ignored
  }

  /// A message removed in the last few seconds that Undo can still put back.
  public struct Removed: Equatable, Sendable {
    public var draft: QueuedDraftDto
    /// Where it stood.
    public var index: Int
    var owner: Owner
    /// This removal's own: a message removed again has another.
    var token: Int
  }

  /// How long Undo is offered: the services keep a removed message as long.
  public static let undoWindow: Duration = .seconds(5)

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private let sleep: @Sendable (Duration) async -> Void
  private var token: AnyObject?
  private var changes: AccountChanges?
  private var accounts: Int { changes?.count ?? 0 }
  private var held: (state: QueueState, owner: Owner)?
  /// `queue.changed` events taken: a reply from before the last one is older
  /// than what it carried.
  private var events = 0
  private var busy: Set<String> = []
  private var removals: [Removed] = []
  /// Removals asked for whose Undo time is not up: it runs from the asking,
  /// as the services' does, not from the answer.
  private var undoable: Set<Int> = []
  private var removalsAsked = 0
  /// Something shown changed: the state, Undo, or a call going out or ending.
  public var onChange: (() -> Void)?

  public init(
    client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int),
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.client = client
    self.current = current
    self.sleep = sleep
    changes = AccountChanges(client) { [weak self] in self?.accountChanged() }
    token = client.watch { [weak self] event in self?.take(event) }
  }

  /// The queue of the chat shown; nil until read for it.
  public var state: QueueState? {
    guard let held, held.owner == owner, held.state.chatId == current().chatId else { return nil }
    return held.state
  }

  /// The messages Undo can still put back, for the chat shown.
  public var removed: [Removed] {
    let now = owner
    return removals.filter { $0.owner == now }
  }

  /// A call for `key` is out: "words" (Queue, Steer, Send Next), "retry", or
  /// a message's id.
  public func isBusy(_ key: String) -> Bool { busy.contains(key) }

  /// Every key with a call out.
  var busyKeys: Set<String> { busy }

  /// The sheet has something to show, or a call out whose answer may bring
  /// it: a message, an Undo, or a removal not answered yet.
  public var shows: Bool { !(state?.drafts.isEmpty ?? true) || !removed.isEmpty || !busy.isEmpty }

  private var owner: Owner { Owner(conversation: current().conversation, accounts: accounts) }

  /// Reads the queue of the chat shown: once the page's subscription names
  /// it, so no `queue.changed` after the read is missed.
  public func refresh() async {
    let owner = owner
    guard let chatId = current().chatId else {
      if held != nil {
        held = nil
        onChange?()
      }
      return
    }
    let seen = events
    guard let state = try? await client.call(Methods.QueueGet.self, ChatRef(id: chatId)),
      self.owner == owner, current().chatId == chatId, events == seen
    else { return }
    take(state, owner)
  }

  // MARK: Words

  /// What the page showed when words were sent off.
  public typealias Shown = (chatId: String?, conversation: Int)

  /// Whether `shown` (nil: now) is still the chat on the page: words go to
  /// the chat they were typed in, or nowhere.
  private func still(_ shown: Shown?) -> Bool {
    guard let shown else { return true }
    return shown.chatId == current().chatId && shown.conversation == current().conversation
  }

  /// Queues `text` with the app composer's whole `tray` (each item's key, as
  /// the page showed it: files still uploading too), for the chat `shown`
  /// when the button was pressed.
  public func add(_ text: String, tray: [String], shown: Shown? = nil) async -> AddOutcome {
    guard still(shown), let chatId = current().chatId, claim("words") else { return .ignored }
    defer { release("words") }
    let owner = owner
    let seen = events
    do {
      let state = try await client.call(
        Methods.QueueAdd.self, QueueAdd(chatId: chatId, text: text, openChat: true, shownTray: tray))
      guard self.owner == owner else { return .ignored }
      if events == seen { take(state, owner) }
      return .queued(firstInSession: state.firstInSession)
    } catch {
      return self.owner == owner ? .refused(NotSent(error)) : .ignored
    }
  }

  /// Hands `text` to the Hermes Desktop turn: Steer, or after it (`steer`
  /// false: Send Next), or Redirect, which changes its course now.
  public func steer(_ text: String, steer: Bool, redirect: Bool = false, shown: Shown? = nil) async -> SteerOutcome {
    guard still(shown), let chatId = current().chatId, claim("words") else { return .ignored }
    defer { release("words") }
    let owner = owner
    do {
      let result = try await client.call(
        Methods.TurnsSteer.self, SteerTurn(chatId: chatId, text: text, steer: steer, redirect: redirect))
      guard self.owner == owner else { return .ignored }
      return result.accepted ? .done : result.uncertain ? .uncertain : .refused
    } catch {
      return self.owner == owner ? .refused : .ignored
    }
  }

  // MARK: The sheet

  public func edit(_ draftId: String, text: String) async -> Outcome {
    await change(draftId) { chatId in
      try await self.client.call(Methods.QueueEdit.self, QueueEdit(chatId: chatId, draftId: draftId, text: text))
    }
  }

  /// Takes a message out; one whose every file had finished uploading can
  /// be put back for `undoWindow`.
  public func remove(_ draft: QueuedDraftDto) async -> Outcome {
    guard let chatId = current().chatId, claim(draft.id) else { return .ignored }
    defer { release(draft.id) }
    let index = state?.drafts.firstIndex { $0.id == draft.id } ?? 0
    let owner = owner
    let seen = events
    removalsAsked += 1
    let token = removalsAsked
    if draft.attachments.allSatisfy({ $0.status == .ready }) {
      undoable.insert(token)
      Task { [weak self, sleep] in
        await sleep(Self.undoWindow)
        self?.expire(token)
      }
    }
    do {
      let state = try await client.call(Methods.QueueRemove.self, QueueDraftRef(chatId: chatId, draftId: draft.id))
      guard self.owner == owner else { return .ignored }
      // Undo is there before the queue without the message is shown: the
      // sheet of a queue's last message stays for it.
      if undoable.contains(token) {
        removals.append(Removed(draft: draft, index: index, owner: owner, token: token))
      }
      if events == seen { take(state, owner) }
      return .done
    } catch {
      return self.owner == owner ? Self.outcome(error) : .ignored
    }
  }

  /// Puts back a removed message. Undo goes once the services answered,
  /// whatever they said; a call that did not reach them leaves it, to press
  /// again while its time lasts.
  public func restore(_ draftId: String) async -> Outcome {
    guard removed.contains(where: { $0.draft.id == draftId }), !isBusy(draftId) else { return .ignored }
    let outcome = await change(draftId) { chatId in
      try await self.client.call(Methods.QueueRestore.self, QueueDraftRef(chatId: chatId, draftId: draftId))
    }
    if !outcome.isFailure { forget(draftId) }
    return outcome
  }

  public func removeFile(_ draftId: String, key: String) async -> Outcome {
    await change(draftId) { chatId in
      try await self.client.call(
        Methods.QueueRemoveFile.self, QueueFileRef(chatId: chatId, draftId: draftId, key: key))
    }
  }

  /// Stops the running answer and sends the message now.
  public func sendNow(_ draftId: String) async -> SendNowOutcome {
    guard let chatId = current().chatId, claim(draftId) else { return .ignored }
    defer { release(draftId) }
    let owner = owner
    let seen = events
    do {
      let result = try await client.call(
        Methods.QueueSendNow.self, QueueDraftRef(chatId: chatId, draftId: draftId))
      guard self.owner == owner else { return .ignored }
      if events == seen { take(result.queue, owner) }
      return switch result.outcome {
      case "admitted": .admitted
      case "blockedByUpload": .waitingForUpload
      case "stopFailed": .stopFailed
      case "admissionFailed": .sendFailed
      default: .nothing
      }
    } catch {
      guard self.owner == owner else { return .ignored }
      return switch Self.outcome(error) {
      case .failed: .failed
      case .refused(let refusal): .refused(refusal)
      default: .ignored
      }
    }
  }

  /// Send for messages held after a failed answer, and Try Again after a
  /// refused batch: both let the queue go again (`queue.retry`), `agreed`
  /// after a yes to what it asked. With `draftId`, a refused `sendNow` of that
  /// message goes on, with it alone.
  public func retry(agreed: String? = nil, draftId: String? = nil) async -> Outcome {
    await change("retry") { chatId in
      try await self.client.call(
        Methods.QueueRetry.self, QueueRetry(id: chatId, earlierMessages: agreed, draftId: draftId))
    }
  }

  // MARK: Owner

  private func claim(_ key: String) -> Bool {
    guard busy.insert(key).inserted else { return false }
    onChange?()
    return true
  }

  private func release(_ key: String) {
    busy.remove(key)
    onChange?()
  }

  /// Runs `call` for `key` in the chat shown, and takes the state it
  /// answers while the page still shows that owner.
  private func change(_ key: String, _ call: @escaping (String) async throws -> QueueState) async -> Outcome {
    guard let chatId = current().chatId, claim(key) else { return .ignored }
    defer { release(key) }
    let owner = owner
    let seen = events
    do {
      let state = try await call(chatId)
      guard self.owner == owner else { return .ignored }
      if events == seen { take(state, owner) }
      return .done
    } catch {
      return self.owner == owner ? Self.outcome(error) : .ignored
    }
  }

  /// A refusal: the message froze or went (`conflict`); the chat's queue
  /// went with its session, or the account signed out (nothing to say).
  private static func outcome(_ error: Error) -> Outcome {
    if let refusal = AlwaysRefusal(error) { return .refused(refusal) }
    if let earlier = (error as? RpcError).flatMap({ EarlierMessages(args: $0.args) }) { return .ask(earlier) }
    if (error as? RpcError)?.args["reason"] == "temporaryChatCannotGoOn" { return .cannotGoOn }
    return switch (error as? RpcError)?.code {
    case .conflict: .conflict
    case .notFound, .sessionExpired: .ignored
    default: .failed
    }
  }

  /// A removal's Undo time is up.
  private func expire(_ token: Int) {
    undoable.remove(token)
    let before = removals.count
    removals.removeAll { $0.token == token }
    if removals.count != before { onChange?() }
  }

  private func forget(_ draftId: String) {
    let before = removals.count
    removals.removeAll { $0.draft.id == draftId }
    if removals.count != before { onChange?() }
  }

  private func take(_ state: QueueState, _ owner: Owner) {
    held = (state, owner)
    // Put back by another way (another window's Undo): its Undo goes.
    removals.removeAll { removed in state.drafts.contains { $0.id == removed.draft.id } }
    onChange?()
  }

  private func accountChanged() {
    held = nil
    removals = []
    onChange?()
    // In doubt it can be the account from before: the chat shown is then the
    // same and nothing subscribes again, so its queue is read again here.
    Task { [weak self] in await self?.refresh() }
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session: what the last one said is read again once the page
      // has subscribed.
      held = nil
      onChange?()
    case .event(_, .success(.queueChanged(let state))) where state.chatId == current().chatId:
      events += 1
      take(state, owner)
    default:
      break
    }
  }
}

/// What the queue's line above the composer says after "N queued
/// messages", by the queue's state.
public enum QueueLine: Equatable, Sendable {
  case sending
  /// The batch was refused: `args` names why where the core has a reason,
  /// and `text` says it in the send's own words, when it has them
  /// (`TranscriptWords.queueRefusal`).
  case refused(args: [String: String]?, text: String?)
  /// The answer it waited for failed: it waits for Send.
  case held
  /// The first message's text, or its files' names.
  case preview(String)

  public init(_ state: QueueState) {
    if state.phase != .idle {
      self = .sending
    } else if state.admissionFailed {
      self = .refused(args: state.refusalArgs, text: state.refusal)
    } else if state.held {
      self = .held
    } else {
      let first = state.drafts.first
      let text = first?.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
      self = .preview(text.isEmpty ? (first?.files.map(\.name).joined(separator: ", ") ?? "") : text)
    }
  }
}
