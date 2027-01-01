import ConduitProtocol
import Foundation

/// The Hermes approval, or else the Hermes question, waiting in the chat the
/// page shows, or a Direct MCP approval, or a LibreChat run's tool call or
/// question: the services put the app's open chat's approvals and its
/// question (a clarify form, a sudo password, a secret, an MCP set-up) to
/// the page as `ui.request`s naming the chat in `detail.chatId` (a
/// LibreChat one in `messageArgs.chatId`), each until
/// it is answered here or on Flutter's card, or the app no longer holds it
/// (`ui.settled`). A window that subscribes is sent the ones still waiting.
/// When several wait, the newest shows, an approval before a question, as
/// on Flutter's card. A request's `timeoutMs` is the earliest the host may
/// give up; it is over only at its `ui.settled`.
///
/// A request belongs to its account and chat. A choice or an answer is sent
/// for the request shown when it was pressed, once: a second press while it
/// is out sends nothing, and a reply once the page shows another chat or
/// account changes nothing. Nothing is ever answered without a press, and
/// the services never answer these by default. A typed password or secret
/// is only ever an argument of the one call that sends it: nothing here
/// keeps it.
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
    /// A folder (`access`) or a site (`network`) Hermes asks to reach, whose
    /// [summary] it is; nil for a command.
    public var kind: String? = nil
    /// A folder's access: `read` or `read_write`.
    public var access: String? = nil
    /// Asked again, as Tailscale held the last answer back.
    public var heldBack: AlwaysRefusal? = nil

    /// The buttons, as Flutter's card has them: Approve and Deny when no
    /// choice is offered, else one a choice, in order.
    public var buttons: [Button] {
      guard !choices.isEmpty else { return [.approve, .deny] }
      return choices.compactMap(Button.init(choice:))
    }

    /// What each button answers.
    public var answers: [String] { buttons.map(\.choice) }
  }

  /// A question Hermes waits on, as the request puts it.
  public struct Question: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
      /// A clarify form, or a plain reply as its one question.
      case clarify([ClarifyQuestion])
      case sudo
      case secret
      /// An MCP server's set-up, answered `approve` or `decline`; either
      /// may be empty when Hermes did not say.
      case mcpSetup(server: String, action: String)
    }

    public var requestId: String
    public var chatId: String
    /// What Hermes says with it; empty when it said nothing.
    public var prompt: String
    public var kind: Kind
    /// A LibreChat run's question (one, answered by its choices' places or
    /// the words typed, [answerLibreChat]); nil for Hermes's.
    public var libreChat: LibreChatAsk? = nil

    /// Answered with a value typed into a secure field.
    public var sensitive: Bool { kind == .sudo || kind == .secret }

    /// May be approved: anything but an MCP request for an action the core
    /// does not name (it sends no action for one, such as a removal), which
    /// only the decline answers, as on Flutter's card.
    public var canApprove: Bool {
      if case .mcpSetup(_, let action) = kind { return !action.isEmpty }
      return true
    }
  }

  /// One question of a clarify form.
  public struct ClarifyQuestion: Equatable, Sendable {
    public var id: String
    public var text: String
    public var choices: [ClarifyChoice]
    public var multiSelect: Bool
    /// Answered already on another surface: shown with its answer, read
    /// only, and not sent from here.
    public var locked: Bool
    /// A locked question's answer; nil when it was skipped.
    public var lockedAnswer: String?
  }

  public struct ClarifyChoice: Equatable, Sendable {
    /// What is sent.
    public var value: String
    public var label: String
    public var recommended: Bool
  }

  /// A Direct connection's MCP tool waiting to run, as the request puts it
  /// (`mcpApproval`): answered `allow`, `allowSession`, `allowAlways` (only
  /// once confirmed, [askAlways]) or `deny`.
  public struct McpApproval: Equatable, Sendable {
    public var requestId: String
    public var chatId: String
    public var serverName: String
    public var toolName: String
    /// The tool's arguments, as the model wrote them: untrusted text.
    public var arguments: String
    /// Asked again because an Always Allow for it could not be remembered,
    /// as the services say (`detail.askedAgain: saveFailed`); asked again
    /// for any other reason, it is simply shown again.
    public var saveFailed = false

    /// The most of the arguments the card shows.
    public static let argumentsLimit = 4_000

    /// The arguments as the card shows them: text only, cut past
    /// [argumentsLimit] characters.
    public var shownArguments: String {
      arguments.count > Self.argumentsLimit ? String(arguments.prefix(Self.argumentsLimit)) + "…" : arguments
    }

    /// What its buttons send straight away; Always Allow is confirmed first.
    static let pressed: Set<String> = ["allow", "allowSession", "deny"]
  }

  /// What is waiting: an approval or a question.
  public enum Shown: Equatable, Sendable {
    case approval(Approval)
    case mcp(McpApproval)
    case libreChatTool(LibreChatTool)
    case question(Question)

    public var requestId: String {
      switch self {
      case .approval(let approval): approval.requestId
      case .mcp(let mcp): mcp.requestId
      case .libreChatTool(let tool): tool.requestId
      case .question(let question): question.requestId
      }
    }

    /// Why Tailscale held the last answer back, when that is why it is asked
    /// again.
    public var heldBack: AlwaysRefusal? {
      switch self {
      case .approval(let approval): approval.heldBack
      case .mcp: nil
      case .libreChatTool(let tool): tool.heldBack
      case .question(let question): question.libreChat?.heldBack
      }
    }

    public var chatId: String {
      switch self {
      case .approval(let approval): approval.chatId
      case .mcp(let mcp): mcp.chatId
      case .libreChatTool(let tool): tool.chatId
      case .question(let question): question.chatId
      }
    }
  }

  /// What an answer to a question came to.
  public enum Answered: Equatable, Sendable {
    /// Hermes took it.
    case taken
    /// Hermes had settled it already (answered elsewhere, or it expired):
    /// it was not sent.
    case settledElsewhere
    /// It did not arrive: the card says so, to be answered again.
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
    /// Nothing to say: not sent (not the request shown, not in its shape,
    /// one already out), or the page has left its chat or account since.
    case ignored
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
  private var waiting: [(request: Shown, accounts: Int)] = []
  /// The requests answered, until their `ui.settled`.
  private var sentFor: Set<Owned> = []
  /// The requests a choice is out for, each its own.
  private var out: Set<Owned> = []
  /// The request whose answer failed: its card says so until pressed again.
  private var failedFor: Owned?
  /// Why `failedFor` failed, when it was refused by Always.
  private var failedRefusal: AlwaysRefusal?
  /// The request the page last announced, while it is shown.
  private var arrived: Owned?
  /// Which LibreChat card each waiting request puts: its kind, title and
  /// place, and what it asks (a call's arguments as offered; a question's
  /// text and options). One put again (after a failed send, or to a new
  /// session) is the same card; another call or question never is. No id
  /// that outlives a re-ask reaches the page, so what it asks is the id.
  private var cards: [String: String] = [:]
  /// The last answer the page sent to a LibreChat card, to put back if the
  /// services put that card again after a failed send.
  private var lastSent: (chatId: String, accounts: Int, card: String, again: LibreChatAgain)?
  /// LibreChat answers that did not reach the services, by card (its chat,
  /// account, kind, title and place): put back when that card comes again.
  /// A session that ends takes the page's requests with it, and the
  /// services put the same card again, under a new id, to the next one.
  /// Kept until the card is answered or settles, or another account takes
  /// charge.
  private var tried: [String: LibreChatAgain] = [:]

  private func triedKey(_ chatId: String, _ card: String, accounts: Int? = nil) -> String {
    "\(accounts ?? self.accounts)\u{0}\(chatId)\u{0}\(card)"
  }
  /// Something shown changed.
  public var onChange: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> String?) {
    self.client = client
    self.current = current
    token = client.watch { [weak self] event in self?.take(event) }
  }

  /// The newest approval waiting in the chat shown.
  public var approval: Approval? {
    for case (.approval(let approval), let asked) in waiting.reversed()
    where asked == accounts && approval.chatId == current() {
      return approval
    }
    return nil
  }

  /// The newest Direct MCP approval waiting in the chat shown, while no
  /// Hermes approval does (a chat is a Direct one or a Hermes session).
  public var mcp: McpApproval? {
    guard approval == nil else { return nil }
    for case (.mcp(let mcp), let asked) in waiting.reversed() where asked == accounts && mcp.chatId == current() {
      return mcp
    }
    return nil
  }

  /// The newest LibreChat tool call waiting in the chat shown, while no
  /// approval of another backend does.
  public var libreChatTool: LibreChatTool? {
    guard approval == nil, mcp == nil else { return nil }
    for case (.libreChatTool(let tool), let asked) in waiting.reversed()
    where asked == accounts && tool.chatId == current() {
      return tool
    }
    return nil
  }

  /// The newest question waiting in the chat shown, Hermes's or a LibreChat
  /// run's, while no approval does.
  public var question: Question? {
    guard approval == nil, mcp == nil, libreChatTool == nil else { return nil }
    for case (.question(let question), let asked) in waiting.reversed()
    where asked == accounts && question.chatId == current() {
      return question
    }
    return nil
  }

  /// What the card shows: an approval, or else the question.
  public var shown: Shown? {
    approval.map(Shown.approval) ?? mcp.map(Shown.mcp) ?? libreChatTool.map(Shown.libreChatTool)
      ?? question.map(Shown.question)
  }

  /// The Direct MCP approval whose Always Allow the page is asking about,
  /// while it is still the one shown: the question goes with it (settled,
  /// another chat, another account).
  public var confirming: String? {
    guard case .mcp(let mcp) = shown, mcp.requestId == alwaysAsked else { return nil }
    return alwaysAsked
  }
  private var alwaysAsked: String?

  private var owned: Owned? {
    guard let shown else { return nil }
    return Owned(accounts: accounts, chatId: shown.chatId, requestId: shown.requestId)
  }

  /// The question shown was answered, and goes at its `ui.settled`.
  public var sent: Bool {
    guard let owned, case .question = shown else { return false }
    return sentFor.contains(owned)
  }

  /// What is shown, while a choice or an answer on it is out.
  public var deciding: String? {
    guard let owned, out.contains(owned) else { return nil }
    return owned.requestId
  }

  /// A choice or an answer is out, for whichever request: nothing shown can
  /// be answered until it is back, so the card's controls wait.
  /// So do those of one answered, which a LibreChat card is while its answer is sent.
  public var busy: Bool { !out.isEmpty || owned.map(sentFor.contains) == true }

  /// The last choice on the approval shown failed.
  public var failed: Bool { failedFor != nil && failedFor == owned }
  /// Set with `failed` when the answer was refused by Always.
  public var refusal: AlwaysRefusal? { failed ? failedRefusal : nil }

  /// What is shown, once each time it comes: what the page announces.
  public func takeArrival() -> Shown? {
    guard let owned else {
      arrived = nil
      return nil
    }
    guard owned != arrived else { return nil }
    arrived = owned
    return shown
  }

  /// Answers the request `requestId` shown when pressed with `choice`. True
  /// once the services took it.
  @discardableResult
  public func choose(_ requestId: String, _ choice: String) async -> Bool {
    let offered =
      switch shown {
      case .approval(let approval): approval.answers.contains(choice)
      case .mcp: McpApproval.pressed.contains(choice)
      default: false
      }
    guard offered else { return false }
    return await respond(requestId, choice)
  }

  /// The Direct MCP approval `requestId` shown, to ask whether to always
  /// allow its tool; nil when it may not be asked now (another request
  /// shown, or an answer out). Nothing is sent until [confirmAlways].
  public func askAlways(_ requestId: String) -> McpApproval? {
    guard case .mcp(let mcp) = shown, mcp.requestId == requestId, !busy else { return nil }
    alwaysAsked = requestId
    return mcp
  }

  /// The person did not confirm Always Allow.
  public func cancelAlways() { alwaysAsked = nil }

  /// Sends Always Allow for `requestId`, once confirmed: true once the
  /// services took it.
  @discardableResult
  public func confirmAlways(_ requestId: String) async -> Bool {
    guard confirming == requestId else { return false }
    alwaysAsked = nil
    guard case .mcp(let mcp) = shown, mcp.requestId == requestId else { return false }
    return await respond(requestId, "allowAlways")
  }

  /// Decides the LibreChat tool call `requestId` shown with `decision`, one
  /// it allows: an edit with `text` as its arguments, only a JSON object; a
  /// response with `text` trimmed, never empty. True once the services took
  /// it.
  @discardableResult
  public func decide(_ requestId: String, _ decision: String, text: String? = nil) async -> Bool {
    guard case .libreChatTool(let tool) = shown, tool.requestId == requestId, tool.decisions.contains(decision)
    else { return false }
    var sent: String?
    switch decision {
    case "edit":
      guard let text, LibreChatEditedArguments.isObject(text) else { return false }
      sent = text
    case "respond":
      let words = (text ?? "").trimmingCharacters(in: HermesClarifyDraft.whitespace)
      guard !words.isEmpty else { return false }
      sent = words
    default: break
    }
    return await respond(requestId, decision, text: sent)
  }

  /// Answers the LibreChat question `requestId` shown: by the `places` of
  /// the choices picked (one, or several when it allows), else by the
  /// `words` typed, trimmed. True once the services took it.
  @discardableResult
  public func answerLibreChat(_ requestId: String, places: [Int], words: String) async -> Bool {
    guard case .question(let question) = shown, question.requestId == requestId, question.libreChat != nil,
      case .clarify(let questions) = question.kind, let asked = questions.first
    else { return false }
    let picked = Array(Set(places)).sorted()
    if !picked.isEmpty {
      guard picked.allSatisfy({ $0 >= 0 && $0 < asked.choices.count }), asked.multiSelect || picked.count == 1
      else { return false }
      let list = "[" + picked.map(String.init).joined(separator: ",") + "]"
      return await respond(requestId, "options", text: list)
    }
    let typed = words.trimmingCharacters(in: HermesClarifyDraft.whitespace)
    guard !typed.isEmpty else { return false }
    return await respond(requestId, "answer", text: typed)
  }

  /// Sends `choice` for the request shown, once: one answer is out at a
  /// time, whichever request it is for.
  private func respond(_ requestId: String, _ choice: String, text: String? = nil) async -> Bool {
    guard let owned, owned.requestId == requestId, !busy, out.insert(owned).inserted else { return false }
    if failedFor == owned { failedFor = nil }
    // Read now: the request's ui.settled may come before its answer's result.
    let card = cards[requestId]
    onChange?()
    defer {
      out.remove(owned)
      onChange?()
    }
    do {
      let result = try await client.call(
        Methods.UiRespond.self, UiResponse(requestId: requestId, choice: choice, text: text))
      // Answered already (on Flutter's card, or by another window): it goes.
      if !result.accepted { drop(requestId) }
      if result.accepted, let card { tried[triedKey(owned.chatId, card)] = nil }
      if result.accepted, let card {
        lastSent = (owned.chatId, owned.accounts, card, LibreChatAgain(choice: choice, text: text ?? ""))
      }
      // Its ui.settled may have come already; a LibreChat card's comes once the
      // answer was sent.
      if result.accepted, waiting.contains(where: { $0.request.requestId == requestId }) { sentFor.insert(owned) }
      return result.accepted && accounts == owned.accounts && current() == owned.chatId
    } catch {
      // The services take the answer and send it later, so a refusal is
      // never this call's.
      if self.owned == owned {
        failedFor = owned
        failedRefusal = nil
      }
      keepTried(owned, card: card, LibreChatAgain(choice: choice, text: text ?? ""))
      return false
    }
  }

  /// A LibreChat answer that did not reach the services (the host's session
  /// down): kept on its card, which stays, so what was typed (an edit's
  /// JSON, a response, a question's words or picks) is there to send again.
  /// Kept for its card even when its request is gone: a new session can
  /// clear the cards before the failed call returns, and its card may be
  /// shown again already, under a new id.
  private func keepTried(_ owned: Owned, card: String?, _ tried: LibreChatAgain) {
    guard !tried.text.isEmpty, let card else { return }
    self.tried[triedKey(owned.chatId, card, accounts: owned.accounts)] = tried
    for place in waiting.indices
    where waiting[place].accounts == owned.accounts && waiting[place].request.chatId == owned.chatId
      && cards[waiting[place].request.requestId] == card
    {
      switch waiting[place].request {
      case .libreChatTool(var tool):
        tool.again = tried
        waiting[place].request = .libreChatTool(tool)
      case .question(var question) where question.libreChat != nil:
        question.libreChat?.again = tried
        waiting[place].request = .question(question)
      default: break
      }
    }
  }

  /// Answers the question `requestId` shown when pressed: a form with
  /// `answers` (one per open question, nil skipping one), a password or a
  /// secret with `value` (empty for Skip), a set-up with `approve` or
  /// `decline`. Each is sent only in its own shape. `value` is passed on and
  /// not kept.
  public func answer(
    _ requestId: String, answers: [HermesClarifyAnswer] = [], value: String? = nil
  ) async -> Answered {
    guard let owned, owned.requestId == requestId, case .question(let question) = shown, question.libreChat == nil
    else { return .ignored }
    let fits =
      switch question.kind {
      case .clarify: value == nil && !answers.isEmpty
      case .sudo, .secret: value != nil && answers.isEmpty
      case .mcpSetup: answers.isEmpty && (value == "decline" || (value == "approve" && question.canApprove))
      }
    guard fits, !sentFor.contains(owned), !busy, out.insert(owned).inserted else { return .ignored }
    if failedFor == owned { failedFor = nil }
    onChange?()
    defer {
      out.remove(owned)
      onChange?()
    }
    let status: HermesDecisionStatus
    var refusal: AlwaysRefusal?
    do {
      status = try await client.call(
        Methods.HermesDecisionsAnswer.self,
        HermesDecisionAnswer(requestId: requestId, answers: answers, value: value)
      ).status
    } catch {
      status = .failed
      refusal = AlwaysRefusal(error)
    }
    // Its ui.settled may come before the answer's result: the request may be
    // gone already.
    let here = accounts == owned.accounts && current() == owned.chatId
    switch status {
    case .answered:
      if waiting.contains(where: { $0.request.requestId == requestId }) { sentFor.insert(owned) }
      return here ? .taken : .ignored
    case .settled:
      drop(requestId)
      return here ? .settledElsewhere : .ignored
    default:
      guard here else { return .ignored }
      failedFor = owned
      failedRefusal = refusal
      return refusal.map { .refused($0) } ?? .failed
    }
  }

  private func drop(_ requestId: String) {
    let gone = waiting.first { $0.request.requestId == requestId }
    let before = waiting.count
    waiting.removeAll { $0.request.requestId == requestId }
    sentFor = sentFor.filter { $0.requestId != requestId }
    // Settled (Stop, answered elsewhere, the chat left): what was tried for
    // its card goes with it. A session that ends sends no ui.settled.
    if let card = cards[requestId], let gone, gone.accounts == accounts {
      tried[triedKey(gone.request.chatId, card)] = nil
    }
    cards[requestId] = nil
    if waiting.count != before { onChange?() }
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session sends the requests still waiting when the page
      // subscribes (a LibreChat card under a new id): what did not reach the
      // services (`tried`) stays for them.
      waiting = []
      sentFor = []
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
      sentFor = []
      failedFor = nil
      tried = [:]
      onChange?()
    case .event(_, .success(.uiRequest(let request))):
      guard
        let shown = Self.approval(request).map(Shown.approval) ?? Self.mcp(request).map(Shown.mcp)
          ?? Self.libreChatTool(request).map(Shown.libreChatTool) ?? Self.libreChatQuestion(request).map(Shown.question)
          ?? Self.question(request).map(Shown.question)
      else { return }
      let put = (request: againAfterFailing(shown, request), accounts: accounts)
      // The same request put again (what it says changed) keeps its place.
      if let place = waiting.firstIndex(where: { $0.request.requestId == shown.requestId }) {
        waiting[place] = put
      } else {
        waiting.append(put)
      }
      onChange?()
    case .event(_, .success(.uiSettled(let settled))):
      drop(settled.requestId)
    default:
      break
    }
  }

  /// A LibreChat card as it arrives, with the answer the page last sent it
  /// when the services put it again after a failed send (they send what was
  /// typed only with a refusal).
  private func againAfterFailing(_ shown: Shown, _ request: UiRequest) -> Shown {
    guard request.kind == .libreChatToolCall || request.kind == .libreChatQuestion else { return shown }
    func text(_ key: String) -> String {
      if case .string(let value) = request.detail[key] { return value }
      return ""
    }
    var asks = [text("editableArguments"), text("arguments"), text("question"), text("description")]
    if case .array(let options) = request.detail["options"] {
      for case .object(let option) in options {
        for key in ["label", "value"] {
          if case .string(let value) = option[key] { asks.append(value) } else { asks.append("") }
        }
      }
    }
    if case .bool(let several) = request.detail["multiSelect"] { asks.append(several ? "several" : "one") }
    // Its pause's own id: two runs can ask the very same thing, and what was
    // kept for one is never the other's. Without it, only the request itself.
    let pause = text("actionId").isEmpty ? "request:\(request.requestId)" : "pause:\(text("actionId"))"
    let card = ([String(describing: request.kind), request.messageArgs["title"] ?? "", request.messageArgs["progress"] ?? "", pause] + asks)
      .joined(separator: "\u{0}")
    cards[request.requestId] = card
    let again: LibreChatAgain
    if let kept = tried[triedKey(shown.chatId, card)] {
      // The same card again (a new session): what did not reach the
      // services comes back with it.
      again = kept
    } else if request.detail["failed"] == .bool(true), let last = lastSent, last.chatId == shown.chatId,
      last.accounts == accounts, last.card == card
    {
      again = last.again
    } else {
      // A card of this chat that is not put again after a failed send: the
      // pause that was answered moved on (the services put its card again
      // at once when its send fails), so what was sent to it goes.
      if request.detail["failed"] != .bool(true), lastSent?.chatId == shown.chatId { lastSent = nil }
      return shown
    }
    switch shown {
    case .libreChatTool(var tool) where tool.again == nil:
      tool.again = again
      return .libreChatTool(tool)
    case .question(var question) where question.libreChat != nil && question.libreChat?.again == nil:
      question.libreChat?.again = again
      return .question(question)
    default: return shown
    }
  }

  /// A Direct MCP approval for the app's open chat, as the request puts it.
  static func mcp(_ request: UiRequest) -> McpApproval? {
    guard request.kind == .mcpApproval, case .string(let chatId) = request.detail["chatId"],
      let server = request.messageArgs["serverName"], !server.isEmpty,
      let tool = request.messageArgs["toolName"], !tool.isEmpty
    else { return nil }
    var arguments = ""
    if case .string(let text) = request.detail["arguments"] { arguments = text }
    return McpApproval(
      requestId: request.requestId, chatId: chatId, serverName: server, toolName: tool, arguments: arguments,
      saveFailed: request.detail["askedAgain"] == .string("saveFailed"))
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
    var kind: String?
    if case .string(let value) = request.detail["approvalKind"], value == "access" || value == "network" { kind = value }
    var access: String?
    if kind == "access", case .string(let value) = request.detail["access"], value == "read" || value == "read_write" {
      access = value
    }
    return Approval(
      requestId: request.requestId, chatId: chatId, summary: request.messageArgs["summary"] ?? "",
      choices: choices, cost: cost, kind: kind, access: access, heldBack: AlwaysRefusal(heldBack: request.detail))
  }

  /// A Hermes question for the app's open chat, as the request puts it.
  static func question(_ request: UiRequest) -> Question? {
    guard case .string(let chatId) = request.detail["chatId"] else { return nil }
    let prompt = request.messageArgs["prompt"] ?? ""
    let kind: Question.Kind
    switch (request.kind, request.messageCode) {
    case (.hermesSudo, _): kind = .sudo
    case (.hermesSecret, _): kind = .secret
    case (.hermesDecision, "hermes.mcpSetup"):
      kind = .mcpSetup(server: request.messageArgs["server"] ?? "", action: request.messageArgs["action"] ?? "")
    case (.hermesClarify, _):
      guard case .array(let raw) = request.detail["questions"] else { return nil }
      let questions = raw.compactMap(clarifyQuestion)
      guard !questions.isEmpty else { return nil }
      kind = .clarify(questions)
    default: return nil
    }
    return Question(requestId: request.requestId, chatId: chatId, prompt: prompt, kind: kind)
  }

  private static func clarifyQuestion(_ raw: JSONValue) -> ClarifyQuestion? {
    guard case .object(let fields) = raw, case .string(let id) = fields["id"], case .string(let text) = fields["text"]
    else { return nil }
    var choices: [ClarifyChoice] = []
    if case .array(let list) = fields["choices"] {
      for case .object(let choice) in list {
        guard case .string(let value) = choice["value"] else { continue }
        var label = value
        if case .string(let shown) = choice["label"], !shown.isEmpty { label = shown }
        var recommended = false
        if case .bool(let flag) = choice["recommended"] { recommended = flag }
        choices.append(ClarifyChoice(value: value, label: label, recommended: recommended))
      }
    }
    func flag(_ key: String) -> Bool {
      if case .bool(let value) = fields[key] { return value }
      return false
    }
    var lockedAnswer: String?
    if case .string(let answer) = fields["lockedAnswer"] { lockedAnswer = answer }
    return ClarifyQuestion(
      id: id, text: text, choices: choices, multiSelect: flag("multiSelect"), locked: flag("locked"),
      lockedAnswer: lockedAnswer)
  }
}
