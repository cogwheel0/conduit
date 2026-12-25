import ConduitProtocol
import Foundation
import os

/// The turns a Hermes Desktop Gateway queued behind the running one in the
/// chat the page shows (`hermes.work.watch`: `queueListed`, `queue` and
/// `connection`), their Edit and Delete (`hermes.work.editQueued` and
/// `removeQueued`), and whether Steer offers Redirect (`composer.options`).
/// The same watch gives the chat's working directory, which the changed
/// files block lists paths from.
///
/// Only a Hermes chat is watched, and the services list a queue only for a
/// Desktop Gateway's session authority: every other chat, and an older
/// gateway, shows none. Every call is for the page's owner when it began
/// (as `ChatQueueModel`'s), and for the connection the queue was read on:
/// a reply once either changed changes nothing.
@MainActor
public final class HermesQueueModel {
  public typealias Owner = ChatQueueModel.Owner

  /// What became of an edit or a removal.
  public enum Outcome: Equatable, Sendable {
    case done
    /// The turn had started: an edit was not used; a removal stopped it.
    case started
    case gone
    case unsupported
    /// Hermes did not answer: the same words saved again go under the same
    /// edit id, which the gateway applies once.
    case unknown
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
    /// Not sent, or answered for an owner or a connection no longer shown.
    case ignored
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s).
  private let current: () -> (chatId: String?, conversation: Int)
  private var token: AnyObject?
  private var changes: AccountChanges?
  private var accounts: Int { changes?.count ?? 0 }
  private var stopped = false
  /// The chat the services follow for the page.
  private var watched: String?
  /// Watches asked for: only the last one's refusal ends what is followed.
  private var watches = 0
  private var held: (work: HermesWork, owner: Owner)?
  /// `hermes.work.changed` events taken: a watch answered after one is
  /// older than what it carried.
  private var events = 0
  private var busy: Set<String> = []
  /// An edit Hermes did not answer, by turn: its words and the id to save
  /// them again under. An id is one edit's: other words are a new edit.
  private var unanswered: [String: (text: String, editId: String, owner: Owner)] = [:]
  /// Redirect, as `composer.options` said for this chat and owner.
  private var offers: (chatId: String, owner: Owner, redirect: Bool)?
  /// The chat and owner whose running turn's options were asked for.
  private var asked: (chatId: String, owner: Owner)?
  /// Something shown changed: the list, Redirect, or a call going out or
  /// ending.
  public var onChange: (() -> Void)?
  /// The queue is now another connection's: what was shown of the last one
  /// goes.
  public var onConnectionChange: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    changes = AccountChanges(client) { [weak self] in self?.accountChanged() }
    token = client.watch { [weak self] event in self?.take(event) }
  }

  /// A Hermes session's chat (`local:hermes_<session>`).
  static func isHermes(_ chatId: String?) -> Bool {
    guard let chatId, chatId.hasPrefix("local:hermes_") else { return false }
    return chatId.count > "local:hermes_".count
  }

  private var owner: Owner { Owner(conversation: current().conversation, accounts: accounts) }

  /// The chat's work as the gateway lists its queue; nil for any other
  /// chat, an older gateway, and until read.
  public var work: HermesWork? {
    guard let held, held.owner == owner, held.work.chatId == current().chatId, held.work.queueListed else {
      return nil
    }
    return held.work
  }

  /// The directory the chat runs its tools in, when Hermes said: a changed
  /// file inside it is listed by its path from there. Any gateway's, queue
  /// or not; nil for any other chat and until read.
  public var workingDirectory: String? {
    guard let held, held.owner == owner, held.work.chatId == current().chatId else { return nil }
    return held.work.workingDirectory
  }

  /// The queued turns, in the order the gateway runs them.
  public var turns: [HermesQueuedTurnDto] { work?.queue ?? [] }

  /// Steer offers Redirect: the gateway serves `session.redirect`.
  public var redirect: Bool {
    guard let offers, offers.owner == owner, offers.chatId == current().chatId else { return false }
    return offers.redirect
  }

  /// A call for the turn `id` is out.
  public func isBusy(_ id: String) -> Bool { busy.contains(id) }

  var busyKeys: Set<String> { busy }

  /// Follows the chat shown, once the page's subscription names it (its
  /// changes come scoped to it): another chat's watch goes.
  public func refresh() async {
    guard !stopped else { return }
    let owner = owner
    let chatId = current().chatId
    if let watched, watched != chatId { unwatch(watched) }
    guard let chatId, Self.isHermes(chatId) else {
      if held != nil {
        held = nil
        onChange?()
      }
      return
    }
    watched = chatId
    watches += 1
    let attempt = watches
    let seen = events
    let work: HermesWork
    do {
      work = try await client.call(Methods.HermesWorkWatch.self, HermesWorkWatch(chatId: chatId))
    } catch {
      // Not followed: no queue shows, and the page's next subscribe asks
      // again. Said in the log, as nothing on the page can say it.
      if watched == chatId, attempt == watches { watched = nil }
      sheetLog.error(
        "hermes-queue-watch-refused \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      return
    }
    guard !stopped, self.owner == owner, current().chatId == chatId, events == seen else { return }
    take(work, owner)
  }

  /// The page goes: nothing is followed for it any more.
  public func stop() {
    stopped = true
    if let watched { unwatch(watched) }
    held = nil
  }

  private func unwatch(_ chatId: String) {
    watched = nil
    Task { [client] in _ = try? await client.call(Methods.HermesWorkUnwatch.self, HermesWorkChat(chatId: chatId)) }
  }

  // MARK: Redirect

  /// Steer is shown for the running turn (or not): its options are read once
  /// a turn, as the gateway's contract is known by then.
  public func steerShown(_ shown: Bool) {
    guard shown else {
      asked = nil
      return
    }
    let owner = owner
    guard let chatId = current().chatId, Self.isHermes(chatId) else { return }
    if let asked, asked.chatId == chatId, asked.owner == owner { return }
    asked = (chatId, owner)
    Task { [weak self, client] in
      guard
        let options = try? await client.call(Methods.ComposerOptions.self, ComposerOptionsQuery(chatId: chatId)),
        let self, self.owner == owner, self.current().chatId == chatId
      else { return }
      self.offers = (chatId, owner, options.redirect)
      self.onChange?()
    }
  }

  // MARK: Edit and Delete

  /// New words for the queued turn `turnId`: the gateway queues them last,
  /// under a new id.
  public func edit(_ turnId: String, text: String) async -> Outcome {
    let owner = owner
    let again = unanswered[turnId].flatMap { $0.text == text && $0.owner == owner ? $0.editId : nil }
    let outcome = await change(turnId) { chatId, connection in
      try await self.client.call(
        Methods.HermesWorkEditQueued.self,
        HermesQueuedTurnEdit(chatId: chatId, turnId: turnId, text: text, editId: again, connection: connection))
    }
    switch outcome.outcome {
    case .unknown:
      if let editId = outcome.editId ?? again { unanswered[turnId] = (text, editId, owner) }
    case .ignored, .failed, .refused:
      break
    default:
      unanswered[turnId] = nil
    }
    return outcome.outcome
  }

  /// Takes the queued turn `turnId` out; one that had started is stopped.
  public func remove(_ turnId: String) async -> Outcome {
    await change(turnId) { chatId, connection in
      try await self.client.call(
        Methods.HermesWorkRemoveQueued.self,
        HermesQueuedTurnRef(chatId: chatId, turnId: turnId, connection: connection))
    }.outcome
  }

  private func change(
    _ turnId: String, _ call: @escaping (String, String?) async throws -> HermesQueueResult
  ) async -> (outcome: Outcome, editId: String?) {
    guard let work, busy.insert(turnId).inserted else { return (.ignored, nil) }
    onChange?()
    defer {
      busy.remove(turnId)
      onChange?()
    }
    let owner = owner
    let connection = work.connection
    do {
      let result = try await call(work.chatId, connection)
      guard still(owner, chatId: work.chatId, connection: connection) else { return (.ignored, nil) }
      let outcome: Outcome =
        switch result.outcome {
        case .done: .done
        case .started: .started
        case .gone: .gone
        case .unsupported: .unsupported
        case .unknown: .unknown
        }
      return (outcome, result.editId)
    } catch {
      // Another gateway is in use (`sessionExpired`): the list goes with it.
      guard still(owner, chatId: work.chatId, connection: connection),
        (error as? RpcError)?.code != .sessionExpired
      else { return (.ignored, nil) }
      return (AlwaysRefusal(error).map { .refused($0) } ?? .failed, nil)
    }
  }

  private func still(_ owner: Owner, chatId: String, connection: String?) -> Bool {
    self.owner == owner && current().chatId == chatId && held?.work.connection == connection
  }

  // MARK: Events

  private func take(_ work: HermesWork, _ owner: Owner) {
    let before = held.flatMap { $0.owner == owner && $0.work.chatId == work.chatId ? $0.work.connection : nil }
    held = (work, owner)
    if let before, before != work.connection {
      unanswered = [:]
      offers = nil
      asked = nil
      onConnectionChange?()
    }
    onChange?()
  }

  private func accountChanged() {
    held = nil
    unanswered = [:]
    offers = nil
    asked = nil
    onChange?()
    Task { [weak self] in await self?.refresh() }
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session follows nothing: the page subscribes again, and the
      // chat is watched again then.
      held = nil
      watched = nil
      onChange?()
    case .event(_, .success(.hermesWorkChanged(let work))) where work.chatId == watched && work.chatId == current().chatId:
      events += 1
      take(work, owner)
    default:
      break
    }
  }
}
