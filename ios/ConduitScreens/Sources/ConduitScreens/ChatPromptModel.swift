import ConduitProtocol
import Foundation

/// The question or approval Open WebUI waits on in the chat the page shows
/// (`chatPrompts.*`): read once the page's subscription names the chat, then
/// taken from `chatPrompts.changed`. The page draws a tool's approval, a
/// confirmation, questions and an MCP server's form; for a kind it does not
/// know, it steps aside to Flutter's page.
///
/// A prompt belongs to its chat and account. A decision or an answer is sent
/// for the prompt shown when it was pressed, once: a second press while one
/// is out sends nothing, and a reply once the page shows another chat or
/// account changes nothing. Nothing is ever answered without a press.
@MainActor
public final class ChatPromptModel {
  /// What the page does with the prompt waiting.
  public enum Shown: Equatable, Sendable {
    case none
    /// Drawn above the queue's line.
    case card(ChatPromptDto)
    /// Flutter's page draws it: the page steps aside.
    case standardPage
  }

  private let client: ScreenHostClient
  /// The chat the page shows now.
  private let current: () -> String?
  private var token: AnyObject?
  private var accounts = 0
  /// The active account as the last `accounts.changed` named it; the outer
  /// nil until one has.
  private var activeAccount: String??
  private var held: (prompt: ChatPromptDto?, chatId: String, accounts: Int)?
  /// `chatPrompts.changed` events taken: a read from before the last one is
  /// older than what it carried.
  private var events = 0
  /// A prompt as it belongs: to its account and chat.
  private struct Owned: Hashable {
    var accounts: Int
    var chatId: String
    var promptId: String
  }

  /// The prompts a decision is out for, each its own: another chat's card
  /// is not held up by it, and its reply ends only its own.
  private var out: Set<Owned> = []
  /// The prompt whose decision failed: its card says so until it is pressed
  /// again or goes.
  private var failedFor: Owned?
  /// Why `failedFor` failed, when it was refused by Always.
  private var failedRefusal: AlwaysRefusal?
  /// The prompt the page last said had arrived, while it is shown.
  private var arrived: Owned?
  /// Counts the arrivals `takeArrival` reported: a card keeps what was
  /// typed for one arrival, and starts again from the server's defaults
  /// when the prompt comes back after the page showed another chat. A
  /// prompt offered again in place (paused, live again) is no new arrival.
  public private(set) var arrival = 0
  /// The form whose last accept the services refused, the arrival it was
  /// pressed on, and the field they named: its card says so until it is
  /// pressed again, goes, or comes back as a fresh draft.
  private var invalid: (owned: Owned, arrival: Int, field: String)?
  /// Something shown changed.
  public var onChange: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> String?) {
    self.client = client
    self.current = current
    token = client.watch { [weak self] event in self?.take(event) }
  }

  /// The prompt waiting in the chat shown; nil until read for it.
  public var prompt: ChatPromptDto? {
    guard let held, held.accounts == accounts, held.chatId == current() else { return nil }
    return held.prompt
  }

  public var shown: Shown {
    guard let prompt else { return .none }
    switch prompt.kind {
    case .toolApproval, .confirmation: return .card(prompt)
    case .askUser: return prompt.questions.isEmpty ? .standardPage : .card(prompt)
    case .elicitation: return prompt.elicitation == nil ? .standardPage : .card(prompt)
    case .unknown: return .standardPage
    }
  }

  /// The prompt shown, as it belongs.
  private var owned: Owned? {
    guard let prompt, let chatId = current() else { return nil }
    return Owned(accounts: accounts, chatId: chatId, promptId: prompt.id)
  }

  /// The prompt shown, while a decision on it is out.
  public var deciding: String? {
    guard let owned, out.contains(owned) else { return nil }
    return owned.promptId
  }

  /// The last decision on the prompt shown failed.
  public var failed: Bool { failedFor != nil && failedFor == owned }
  /// Set with `failed` when the decision was refused by Always.
  public var refusal: AlwaysRefusal? { failed ? failedRefusal : nil }

  /// The field the last accept of the form shown did not pass, by name.
  public var invalidField: String? {
    guard let invalid, invalid.owned == owned, invalid.arrival == arrival else { return nil }
    return invalid.field
  }

  /// The prompt shown, once each time it comes: what the page announces or
  /// steps aside for when it arrives. One that leaves and comes back (the
  /// page showed another chat meanwhile) arrives again.
  public func takeArrival() -> Shown {
    guard let owned else {
      arrived = nil
      return .none
    }
    guard owned != arrived else { return .none }
    arrived = owned
    arrival += 1
    return shown
  }

  /// Reads the chat's prompt: once the page's subscription names it, so no
  /// `chatPrompts.changed` after the read is missed.
  public func refresh() async {
    let accounts = accounts
    guard let chatId = current() else {
      if held != nil {
        held = nil
        onChange?()
      }
      return
    }
    let seen = events
    guard let state = try? await client.call(Methods.ChatPromptsGet.self, ChatPromptRef(chatId: chatId)),
      self.accounts == accounts, current() == chatId, events == seen
    else { return }
    take(state, accounts)
  }

  /// Approves or refuses the prompt `id` shown when pressed (or confirms or
  /// cancels it, or declines its questions). True once the services took it.
  @discardableResult
  public func decide(_ id: String, approved: Bool) async -> Bool {
    await send(id) { chatId in
      try await self.client.call(
        Methods.ChatPromptsDecide.self, ChatPromptDecision(chatId: chatId, promptId: id, approved: approved))
    }
  }

  /// Answers the questions of the prompt `id` shown when pressed. True once
  /// the services took it.
  @discardableResult
  public func answer(_ id: String, _ answers: [ChatPromptAnswerItem]) async -> Bool {
    await send(id) { chatId in
      try await self.client.call(
        Methods.ChatPromptsAnswer.self, ChatPromptAnswer(chatId: chatId, promptId: id, answers: answers))
    }
  }

  /// Answers the form `id` shown when pressed: an accept with `values`, or
  /// Decline or Cancel. Nothing is sent while it waits for its connection.
  /// True once the services took it; an accept they refuse names the field
  /// that failed (`invalidField`) and the form keeps waiting.
  @discardableResult
  public func elicit(
    _ id: String, _ action: ChatElicitationAction, _ values: [ChatElicitationValueDto] = []
  ) async -> Bool {
    guard let pressed = owned, pressed.promptId == id, prompt?.reconnecting != true else { return false }
    let pressedOn = arrival
    if invalid?.owned == pressed { invalid = nil }
    var named: String?
    let taken = await send(id) { chatId in
      let result = try await self.client.call(
        Methods.ChatPromptsElicit.self,
        ChatPromptElicitation(chatId: chatId, promptId: id, action: action, values: values))
      named = result.invalidField
      return AcceptedResult(accepted: result.accepted)
    }
    if let named, owned == pressed, arrival == pressedOn {
      invalid = (pressed, pressedOn, named)
      onChange?()
    }
    return taken
  }

  /// Sends `call` for the prompt `id`, once, for the prompt as it belongs
  /// when pressed.
  private func send(_ id: String, _ call: (String) async throws -> AcceptedResult) async -> Bool {
    guard let owned, owned.promptId == id, out.insert(owned).inserted else { return false }
    if failedFor == owned { failedFor = nil }
    onChange?()
    defer {
      out.remove(owned)
      onChange?()
    }
    do {
      let result = try await call(owned.chatId)
      return result.accepted && self.owned == owned
    } catch {
      if self.owned == owned {
        failedFor = owned
        failedRefusal = AlwaysRefusal(error)
      }
      return false
    }
  }

  private func take(_ state: ChatPromptState, _ accounts: Int) {
    held = (state.prompt, state.chatId, accounts)
    if let failed = failedFor, failed.chatId == state.chatId, failed.promptId != state.prompt?.id {
      failedFor = nil
    }
    if let named = invalid, named.owned.chatId == state.chatId, named.owned.promptId != state.prompt?.id {
      invalid = nil
    }
    onChange?()
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session: read again once the page has subscribed.
      held = nil
      onChange?()
    case .event(_, .success(.accountsChanged(let changed))):
      // Sent for any change to the account list too. The services take a
      // prompt away themselves when the account in charge changes
      // (`chatPrompts.changed`), so only a change of the active account
      // clears here.
      let before = activeAccount
      activeAccount = changed.activeAccountId
      guard let before, before != changed.activeAccountId else { return }
      accounts += 1
      held = nil
      failedFor = nil
      invalid = nil
      onChange?()
      Task { [weak self] in await self?.refresh() }
    case .event(_, .success(.chatPromptsChanged(let state))) where state.chatId == current():
      events += 1
      take(state, accounts)
    default:
      break
    }
  }
}
