import ConduitProtocol
import Foundation

/// The Hermes approval waiting in the chat the page shows: the services put
/// the app's open chat's approvals to the page as `ui.request`s
/// (`hermesDecision` with `hermes.approval`, naming the chat in
/// `detail.chatId`), each until it is answered here or on Flutter's card,
/// or the app no longer holds it (`ui.settled`). A window that subscribes
/// is sent the ones still waiting. When several wait, the newest shows, as
/// on Flutter's card.
///
/// A request belongs to its account and chat. A choice is sent for the
/// request shown when it was pressed, once: a second press while it is out
/// sends nothing, and a reply once the page shows another chat or account
/// changes nothing. Nothing is ever answered without a press, and the
/// services never answer these by default.
@MainActor
public final class ChatApprovalModel {
  /// A paid tool's price and the chat's spend, as the request carries it.
  public struct Cost: Equatable, Sendable {
    public var price: String?
    public var approximate = false
    public var note: String?
    public var spent: String?
    public var limit: String?
    public var server: String?
    public var overLimit = false
  }

  public struct Approval: Equatable, Sendable {
    public var requestId: String
    public var chatId: String
    /// What Hermes wants to do, as it says it; empty when it said nothing.
    public var summary: String
    /// The choices offered, in Hermes's order, from `once`, `session`,
    /// `always` and `deny`: the core has dropped the ones a call over the
    /// spend limit may not have. None when Hermes offered none.
    public var choices: [String]
    public var cost: Cost?

    /// The buttons, as Flutter's card has them: Approve and Deny when no
    /// choice is offered, else one a choice, in order.
    public var buttons: [Button] {
      guard !choices.isEmpty else { return [.approve, .deny] }
      return choices.compactMap(Button.init(choice:))
    }

    /// What each button answers.
    public var answers: [String] { buttons.map(\.choice) }
  }

  /// One button of the card.
  public enum Button: Equatable, Sendable {
    /// "Approve": a request with no choices offered, answered `once`.
    case approve
    case allowOnce, allowSession, alwaysAllow, deny

    init?(choice: String) {
      switch choice {
      case "once": self = .allowOnce
      case "session": self = .allowSession
      case "always": self = .alwaysAllow
      case "deny": self = .deny
      default: return nil
      }
    }

    /// What it answers with.
    public var choice: String {
      switch self {
      case .approve, .allowOnce: "once"
      case .allowSession: "session"
      case .alwaysAllow: "always"
      case .deny: "deny"
      }
    }
  }

  /// A request as it belongs: to its account and chat.
  private struct Owned: Hashable {
    var accounts: Int
    var chatId: String
    var requestId: String
  }

  private let client: ScreenHostClient
  /// The chat the page shows now.
  private let current: () -> String?
  private var token: AnyObject?
  private var accounts = 0
  /// The active account as the last `accounts.changed` named it; the outer
  /// nil until one has.
  private var activeAccount: String??
  /// The requests waiting, oldest first, each with the account it came under.
  private var waiting: [(approval: Approval, accounts: Int)] = []
  /// The requests a choice is out for, each its own.
  private var out: Set<Owned> = []
  /// The request whose answer failed: its card says so until pressed again.
  private var failedFor: Owned?
  /// The request the page last announced, while it is shown.
  private var arrived: Owned?
  /// Something shown changed.
  public var onChange: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> String?) {
    self.client = client
    self.current = current
    token = client.watch { [weak self] event in self?.take(event) }
  }

  /// The newest approval waiting in the chat shown.
  public var approval: Approval? {
    guard let chatId = current() else { return nil }
    return waiting.last { $0.accounts == accounts && $0.approval.chatId == chatId }?.approval
  }

  private var owned: Owned? {
    guard let approval else { return nil }
    return Owned(accounts: accounts, chatId: approval.chatId, requestId: approval.requestId)
  }

  /// The approval shown, while a choice on it is out.
  public var deciding: String? {
    guard let owned, out.contains(owned) else { return nil }
    return owned.requestId
  }

  /// The last choice on the approval shown failed.
  public var failed: Bool { failedFor != nil && failedFor == owned }

  /// The approval shown, once each time it comes: what the page announces.
  public func takeArrival() -> Approval? {
    guard let owned else {
      arrived = nil
      return nil
    }
    guard owned != arrived else { return nil }
    arrived = owned
    return approval
  }

  /// Answers the request `requestId` shown when pressed with `choice`. True
  /// once the services took it.
  @discardableResult
  public func choose(_ requestId: String, _ choice: String) async -> Bool {
    guard let owned, owned.requestId == requestId, approval?.answers.contains(choice) == true,
      out.insert(owned).inserted
    else { return false }
    if failedFor == owned { failedFor = nil }
    onChange?()
    defer {
      out.remove(owned)
      onChange?()
    }
    do {
      let result = try await client.call(
        Methods.UiRespond.self, UiResponse(requestId: requestId, choice: choice))
      // Answered already (on Flutter's card, or by another window): it goes.
      if !result.accepted { drop(requestId) }
      // Its ui.settled comes before the answer is taken, so the request may
      // be gone already.
      return result.accepted && accounts == owned.accounts && current() == owned.chatId
    } catch {
      if self.owned == owned { failedFor = owned }
      return false
    }
  }

  private func drop(_ requestId: String) {
    let before = waiting.count
    waiting.removeAll { $0.approval.requestId == requestId }
    if waiting.count != before { onChange?() }
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session sends the requests still waiting when the page
      // subscribes.
      waiting = []
      onChange?()
    case .event(_, .success(.accountsChanged(let changed))):
      // Sent for any change to the account list (another account removed
      // or signed in) too. The services take a request back themselves
      // when the account in charge changes (`ui.settled`) and put it again
      // if it still waits; nothing sends one that stays, so only a change of
      // the active account clears here.
      let before = activeAccount
      activeAccount = changed.activeAccountId
      guard let before, before != changed.activeAccountId else { return }
      accounts += 1
      waiting = []
      failedFor = nil
      onChange?()
    case .event(_, .success(.uiRequest(let request))):
      guard let approval = Self.approval(request) else { return }
      waiting.removeAll { $0.approval.requestId == approval.requestId }
      waiting.append((approval, accounts))
      onChange?()
    case .event(_, .success(.uiSettled(let settled))):
      drop(settled.requestId)
    default:
      break
    }
  }

  /// A Hermes approval for the app's open chat, as the request puts it.
  static func approval(_ request: UiRequest) -> Approval? {
    guard request.kind == .hermesDecision, request.messageCode == "hermes.approval",
      case .string(let chatId) = request.detail["chatId"]
    else { return nil }
    var choices: [String] = []
    if case .array(let list) = request.detail["choices"] {
      for case .string(let choice) in list { choices.append(choice) }
    }
    var cost: Cost?
    if case .object(let raw) = request.detail["cost"] {
      func text(_ key: String) -> String? {
        if case .string(let value) = raw[key], !value.isEmpty { return value }
        return nil
      }
      func flag(_ key: String) -> Bool {
        if case .bool(let value) = raw[key] { return value }
        return false
      }
      cost = Cost(
        price: text("price"), approximate: flag("approximate"), note: text("note"), spent: text("spent"),
        limit: text("limit"), server: text("server"), overLimit: flag("overLimit"))
    }
    return Approval(
      requestId: request.requestId, chatId: chatId, summary: request.messageArgs["summary"] ?? "",
      choices: choices, cost: cost)
  }
}
