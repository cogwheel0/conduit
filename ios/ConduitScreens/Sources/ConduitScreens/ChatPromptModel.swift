import ConduitProtocol
import Foundation

/// The question or approval Open WebUI waits on in the chat the page shows
/// (`chatPrompts.*`): read once the page's subscription names the chat, then
/// taken from `chatPrompts.changed`. The page draws a tool's approval and a
/// confirmation; for questions it steps aside to Flutter's page, which draws
/// them.
///
/// A prompt belongs to its chat and account. A decision is sent for the
/// prompt shown when it was pressed, once: a second press while it is out
/// sends nothing, and a reply once the page shows another chat or account
/// changes nothing. Nothing is ever answered without a press.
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
  private var held: (prompt: ChatPromptDto?, chatId: String, accounts: Int)?
  /// `chatPrompts.changed` events taken: a read from before the last one is
  /// older than what it carried.
  private var events = 0
  /// The prompt a decision is out for.
  public private(set) var deciding: String?
  /// The prompt whose decision failed: its card says so until it is pressed
  /// again or goes.
  private var failedFor: String?
  /// The prompt the page last said had arrived.
  private var arrived: String?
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
    case .askUser, .elicitation, .unknown: return .standardPage
    }
  }

  /// The last decision on the prompt shown failed.
  public var failed: Bool { failedFor != nil && failedFor == prompt?.id }

  /// The prompt shown, once each: what the page announces or steps aside
  /// for when it arrives.
  public func takeArrival() -> Shown {
    guard let prompt, prompt.id != arrived else { return .none }
    arrived = prompt.id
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
  /// cancels it). True once the services took it.
  @discardableResult
  public func decide(_ id: String, approved: Bool) async -> Bool {
    guard deciding == nil, let chatId = current(), prompt?.id == id else { return false }
    let accounts = accounts
    deciding = id
    failedFor = nil
    onChange?()
    defer {
      deciding = nil
      onChange?()
    }
    do {
      let result = try await client.call(
        Methods.ChatPromptsDecide.self, ChatPromptDecision(chatId: chatId, promptId: id, approved: approved))
      return result.accepted && self.accounts == accounts && current() == chatId
    } catch {
      if self.accounts == accounts, current() == chatId, prompt?.id == id { failedFor = id }
      return false
    }
  }

  private func take(_ state: ChatPromptState, _ accounts: Int) {
    held = (state.prompt, state.chatId, accounts)
    if failedFor != state.prompt?.id { failedFor = nil }
    onChange?()
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session: read again once the page has subscribed.
      held = nil
      onChange?()
    case .event(_, .success(.accountsChanged)):
      accounts += 1
      held = nil
      failedFor = nil
      onChange?()
      // The event also comes when an account that is not the open one goes:
      // the chat shown is then the same and nothing subscribes again.
      Task { [weak self] in await self?.refresh() }
    case .event(_, .success(.chatPromptsChanged(let state))) where state.chatId == current():
      events += 1
      take(state, accounts)
    default:
      break
    }
  }
}
