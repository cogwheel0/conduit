import ConduitProtocol
import Foundation

/// What the native chat page's composer does: Send, and while an answer
/// runs what the core's busy rule offers (`ChatPageBusy.swift`).
public enum ComposerRules {
  /// Whether a send may go out: none while dictation writes the draft,
  /// from the button, a key or a follow-up alike (Done finishes it first).
  public static func sends(dictation: ChatPageFacts.Dictation) -> Bool {
    dictation == .idle
  }

  /// Whether plus shows: until the app has said its panel lists nothing
  /// for this chat (`attachOffered` false). Not told yet is not nothing
  /// offered, so plus never pops in after the page shows.
  public static func plusShown(attachOffered: Bool?) -> Bool {
    attachOffered ?? true
  }

  /// What a send names of the tray it showed (`SendTurn.shownTray`): every
  /// file that finished uploading and every context attachment. A file
  /// still on its way stays for the next message, as the standard page's.
  public static func shownTray(_ tray: [ChatPageFacts.TrayItem]) -> [String] {
    tray.filter { $0.context || $0.status == .completed }.map(\.key)
  }

  /// What a send takes of the tray: `files` are drawn with its question,
  /// `shown` is what it names (`SendTurn.shownTray`). The composer's own
  /// Send (`draft`) takes what the page showed. A suggestion tapped under an
  /// answer is not the draft: it draws no files and names no tray; it goes
  /// as a follow-up (`SendTurn.followUp`), which takes nothing from the
  /// tray and leaves it for the next message, as the standard page's.
  public static func sendTakes(_ tray: [ChatPageFacts.TrayItem], draft: Bool)
    -> (files: [ChatPageFacts.TrayItem], shown: [String]?)
  {
    guard draft else { return ([], nil) }
    return (tray.filter { !$0.context && $0.status == .completed }, shownTray(tray))
  }

  /// Whether the draft with `tray` sends, as the standard composer's Send
  /// (`draftHasSendableContent`, every file uploaded): words, or a file that
  /// finished uploading, and no file still on its way or failed. Context
  /// alone is no message.
  public static func sendable(text: String, tray: [ChatPageFacts.TrayItem]) -> Bool {
    let files = tray.filter { !$0.context }
    guard files.allSatisfy({ $0.status == .completed }) else { return false }
    return !trimmed(text).isEmpty || !files.isEmpty
  }

  /// Return on a hardware keyboard, with what was held.
  public enum Key: Sendable {
    case plain
    case shift
    case command
  }

  /// Whether a Return sends: ⌘↩ always, ↩ with the app's Send on Enter,
  /// ⇧↩ never (a new line). The on-screen Return is always a new line.
  /// While an input method holds marked text (`composing`), Return is its
  /// own: it confirms the text, and nothing is sent.
  public static func sends(_ key: Key, sendOnEnter: Bool, composing: Bool) -> Bool {
    if composing { return false }
    return switch key {
    case .command: true
    case .plain: sendOnEnter
    case .shift: false
    }
  }

  /// Whether the field takes ↩ and ⇧↩ from the system: with Send on Enter,
  /// and never while an input method composes.
  public static func takesReturn(sendOnEnter: Bool, composing: Bool) -> Bool {
    sendOnEnter && !composing
  }

  /// A question edited in the composer: being typed, or sent and waiting
  /// for the app's edit to answer.
  public enum EditState: Equatable, Sendable {
    case typing
    case sending
  }

  /// Whether the field takes typing: an edit's own words while it is typed,
  /// none while it is on its way (the draft comes back when it is
  /// accepted, and anything typed meanwhile would go), else once Flutter's
  /// composer holds the chat's draft (`SharedDraft.composerHolds`).
  /// None while dictation writes the draft either: it applies its words
  /// only while the draft is what it last wrote.
  public static func takesTyping(
    editing: EditState?, composerHolds: Bool, dictation: ChatPageFacts.Dictation = .idle
  ) -> Bool {
    if dictation != .idle { return false }
    return switch editing {
    case .typing: true
    case .sending: false
    case nil: composerHolds
    }
  }

  /// Whether `words`, which a dictation left to be sent, go out now, never,
  /// or (nil) wait for the app to say that the dictation is over. Never in a
  /// field that holds anything else, such as another chat's draft or an edit.
  public static func sendsDictated(
    _ words: String, dictation: ChatPageFacts.Dictation, field: String, editing: Bool
  ) -> Bool? {
    dictation == .idle ? !editing && field == words : nil
  }

  static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// The question edited in the composer, one session at a time: each begin
/// is a session of its own, so the answer to an edit sent from a session
/// cancelled since leaves the next one alone.
public struct ComposerEditing: Equatable, Sendable {
  public struct Edit: Equatable, Sendable {
    public var messageId: String
    /// Its words when the edit began.
    public var original: String
    /// The model's conversation it began in.
    public var conversation: Int
    public var session: Int
    public var sending = false
  }

  /// What became of an edit that was sent.
  public enum Outcome: Equatable, Sendable {
    /// Its session ended or another began: nothing on the page changes.
    case stale
    /// Accepted: the edit ends.
    case accepted
    /// Refused: the edit stays open with its words.
    case refused
  }

  public private(set) var current: Edit?
  private var sessions = 0
  /// How many edits have begun: it moves on with each, open or ended.
  public var begun: Int { sessions }

  public init() {}

  public var state: ComposerRules.EditState? {
    current.map { $0.sending ? .sending : .typing }
  }

  public mutating func begin(_ messageId: String, original: String, conversation: Int) {
    sessions += 1
    current = Edit(messageId: messageId, original: original, conversation: conversation, session: sessions)
  }

  public mutating func end() { current = nil }

  /// Marks the edit sent: the session its answer is matched by; nil when no
  /// edit is open or one is already on its way.
  public mutating func send() -> Int? {
    guard let edit = current, !edit.sending else { return nil }
    current?.sending = true
    return edit.session
  }

  public mutating func answered(_ session: Int, accepted: Bool) -> Outcome {
    guard let edit = current, edit.session == session, edit.sending else { return .stale }
    if accepted {
      current = nil
      return .accepted
    }
    current?.sending = false
    return .refused
  }
}

/// What the page logs of a refused action: only fixed text, so nothing a
/// server or a model wrote reaches the device's log. The action is the
/// page's own word; the code is one of the protocol's error codes (one this
/// build does not know is `other`); the reason is one of the services' own
/// words (any other is `other`); a refusal that is not the services' is
/// named by its Swift type. The services' `debugMessage` can carry a
/// backend's own text and is never logged.
public enum RefusalLog {
  /// The `reason` words the services refuse turns and messages with.
  static let reasons = Set(BackendRefusal.allCases.filter { $0 != .modelGone }.map(\.rawValue)).union([
    "account", "accountChanged", "appChat", "busy", "changed", "closed", "composerHolds", "deleting",
    "earlierMessagesNotSent", "generating", "libreChatTemporaryChat", "notFound", "readOnly", "responseRunning", "responseWaiting", "saving", "stopped",
    "superseded", "temporaryChatCannotGoOn", "temporaryChatNotAllowed", "temporaryLocked", "temporaryNotOffered", "unavailable", "unsupported",
  ]).union(AlwaysRefusal.reasons)

  public static func line(_ action: String, _ error: Error, answering: Bool, heldAside: Bool = false) -> String {
    var words = ["\(action)-refused"]
    if let refusal = error as? RpcError {
      if case .other = refusal.code { words.append("code=other") } else { words.append("code=\(refusal.code)") }
      let reason = refusal.args["reason"].map { reasons.contains($0) ? $0 : "other" } ?? "none"
      words.append("reason=\(reason)")
    } else {
      words.append("code=none reason=none error=\(type(of: error))")
    }
    words.append("page-answering=\(answering) held-aside=\(heldAside)")
    return words.joined(separator: " ")
  }
}

/// Why a message sent from the page did not go.
public enum NotSent: Equatable, Sendable {
  /// No model to send with.
  case noModels
  /// A reply is still running in the chat.
  case replyRunning
  /// The chat's backend cannot take it, for a reason nobody named.
  case notReady
  /// The chat's backend cannot take it, and why.
  case backend(BackendRefusal)
  /// Flutter's composer holds files or context for its next message, which
  /// a send that names no tray may not take.
  case composerHolds
  /// The app opened another chat while it was on its way.
  case chatClosed
  /// Stopped before it went out: the text goes back, no row says so.
  case stopped
  /// A LibreChat chat in temporary mode, which LibreChat cannot send.
  case libreChatTemporary
  /// A new temporary chat, which the account's server has switched off.
  case temporaryNotAllowed
  /// A temporary chat that would go on as one of an account that may not have
  /// them.
  case temporaryChatCannotGoOn
  /// The tray is not what the page showed (an item gone, or one ready that
  /// it did not name): it shows the tray as it is now.
  case trayChanged
  /// A file it named has not finished uploading.
  case trayNotReady
  /// Hermes files outside a Hermes chat, or for a model that is not one.
  case hermesFiles(notAHermesModel: Bool)
  /// A file that was not taken, by the core's `FileRefusalReason`, with the
  /// file's name and the limit (a count, or megabytes) where it has them.
  case fileRefused(reason: String, name: String?, limit: Int?)
  /// Context for a Direct connection on the device, which takes none.
  case contextNotOffered
  /// A comparison the core refused (`ComparisonRefusal`), with the models
  /// it names and a settings conflict's source. Nothing was written: no
  /// row says so, the text goes back, and the page says why.
  case comparison(reason: String, models: [String], source: String?)
  /// The server is set to Always use Tailscale, which isn't on.
  case always(AlwaysRefusal)
  /// The account's settings, which hold a tool server or terminal picked for
  /// it, could not be read.
  case settingsUnread
  /// To be asked before what a temporary chat told a Direct or Apple model
  /// goes to the account's server: no row says so, the text goes back, and
  /// the page asks.
  case earlierMessages(EarlierMessages)
  /// Anything else, a conflict that does not say a reply runs included.
  case failed

  /// The page offers the way to Flutter's, which can do more about it.
  var opensStandardPage: Bool {
    switch self {
    case .notReady: true
    case .backend(let refusal): refusal.opensStandardPage
    default: false
    }
  }

  public init(_ error: Error) {
    if let held = error as? RefusalHeldAside {
      self.init(held.refusal)
      return
    }
    if let refusal = AlwaysRefusal(error) {
      self = .always(refusal)
      return
    }
    guard let error = error as? RpcError else {
      self = .failed
      return
    }
    // The app opened another chat while it waited, whichever code says so
    // (a conflict, or the turn's chat closed before it started).
    if error.args["reason"] == "closed" {
      self = .chatClosed
      return
    }
    if error.args["reason"] == "settingsUnread" {
      self = .settingsUnread
      return
    }
    if let earlier = EarlierMessages(args: error.args) {
      self = .earlierMessages(earlier)
      return
    }
    if let refusal = BackendRefusal(args: error.args) {
      self = .backend(refusal)
      return
    }
    switch error.code {
    case .conflict:
      switch error.args["reason"] {
      case "composerHolds": self = .composerHolds
      case "closed": self = .chatClosed
      case "generating": self = .replyRunning
      case "stopped": self = .stopped
      case "trayChanged": self = .trayChanged
      case "trayNotReady": self = .trayNotReady
      case "hermesFiles": self = .hermesFiles(notAHermesModel: error.args["refusal"] == "notAHermesModel")
      // Saving, deleting, merging, a branch, or one this build does not
      // know: never a reply said to run.
      default: self = .failed
      }
    case .unsupported:
      switch error.args["reason"] {
      case "libreChatTemporaryChat": self = .libreChatTemporary
      case "temporaryChatNotAllowed": self = .temporaryNotAllowed
      case "temporaryChatCannotGoOn": self = .temporaryChatCannotGoOn
      case "contextNotOffered": self = .contextNotOffered
      // The one refusal of a turn that names none: a server without models.
      case nil: self = .noModels
      default: self = .failed
      }
    case .unauthenticated, .notFound, .sessionExpired: self = .notReady
    case .invalidParams where error.args["reason"] == "fileRefused":
      self = .fileRefused(
        reason: error.args["refusal"] ?? "", name: error.args["name"], limit: error.args["limit"].flatMap(Int.init))
    case .invalidParams where ComparisonRefusal.reasons.contains(error.args["reason"] ?? ""):
      self = .comparison(
        reason: error.args["reason"] ?? "", models: ComparisonRefusal.ids(error.args["models"]),
        source: error.args["source"])
    default: self = .failed
    }
  }
}

/// The draft the page shares with Flutter's composer, which keeps it: what
/// the page shows, for which chat, and its own edits counted. What Flutter
/// tells is taken only once Flutter has every edit typed here, so an older
/// echo never overwrites newer typing.
public struct SharedDraft: Equatable, Sendable {
  public private(set) var text = ""
  public private(set) var chatId: String?
  public private(set) var revision = 0
  /// Flutter's composer holds the shown chat's draft, read from its store
  /// (or its read failed, and the field is the person's own): only then
  /// does the field take typing. Before, a saved draft may still arrive,
  /// and an edit made for it would be refused, then replaced by it.
  public private(set) var composerHolds = false

  public init() {}

  /// Another chat shows: nothing of the last one's draft stays in view.
  /// True when that cleared the text.
  public mutating func show(chat: String?) -> Bool {
    guard chat != chatId else { return false }
    chatId = chat
    composerHolds = false
    let had = !text.isEmpty
    text = ""
    return had
  }

  /// The person changed the text: the edit's number, to send with it.
  public mutating func edit(_ text: String) -> Int {
    self.text = text
    revision += 1
    return revision
  }

  /// What Flutter's composer holds now. The text the page shows from now
  /// on, or nil to keep what it shows.
  public mutating func told(
    draft: String, chatId draftChat: String?, revision taken: Int, read: ChatPageFacts.DraftRead = .read
  ) -> String? {
    composerHolds = draftChat == chatId && read != .unknown
    guard taken == revision, draftChat == chatId, draft != text else { return nil }
    text = draft
    return draft
  }
}

/// Whether an answer's bar offers Regenerate (Retry on an error answer),
/// as the bar's actions say (`BarActions`).
public enum RegenerateOffer: Equatable, Sendable {
  case hidden
  case offered(enabled: Bool, retry: Bool)

  /// Not in a coding agent's chat, nor on an answer a coding agent wrote
  /// (`assistantAllowsRegenerate`).
  public static func allows(chatRegenerates: Bool, answerModel: String?) -> Bool {
    chatRegenerates && !isTerminalAgentModelId(answerModel)
  }

  /// The core's `isTerminalAgentModelId`: `agent:<terminal>:<provider>:<model>`,
  /// the terminal and model percent-encoded, none of the three empty.
  static func isTerminalAgentModelId(_ id: String?) -> Bool {
    guard let id, id.hasPrefix("agent:") else { return false }
    let rest = Substring(id.dropFirst("agent:".count))
    guard let first = rest.firstIndex(of: ":"), first > rest.startIndex else { return false }
    let afterFirst = rest.index(after: first)
    guard let second = rest[afterFirst...].firstIndex(of: ":"), second > afterFirst,
      rest.index(after: second) < rest.endIndex
    else { return false }
    guard let terminal = String(rest[..<first]).removingPercentEncoding,
      let model = String(rest[rest.index(after: second)...]).removingPercentEncoding
    else { return false }
    return !terminal.isEmpty && !rest[afterFirst..<second].isEmpty && !model.isEmpty
  }
}

/// The room a list keeps under its end while the question sent from the
/// page is its last: enough for that question to sit at the list's top
/// (`visibleHeight` is what shows between the bars), none once what
/// follows it fills the view.
public enum PinnedTurn {
  public static func endSpace(visibleHeight: Double, questionTop: Double, contentEnd: Double) -> Double {
    max(0, visibleHeight - (contentEnd - questionTop))
  }

  /// One layout pass of taking the sent question to the list's top.
  public struct Correction: Equatable, Sendable {
    /// Where the list scrolls now; nil to stay.
    public var offset: Double?
    /// The question is measured where it belongs: the pin holds no more.
    public var done: Bool

    public init(offset: Double?, done: Bool) {
      self.offset = offset
      self.done = done
    }
  }

  /// The question's top as laid out now (`questionTop`, in the list's
  /// coordinates), which is an estimate until its own row is `measured`:
  /// rows above it that never showed have estimated heights, and drawing
  /// them moves it. So the list goes where the question is thought to be,
  /// and corrects on every pass until the question is measured at the top
  /// (or the list can go no further).
  public static func correction(
    questionTop: Double, measured: Bool, offset: Double, listTop: Double, maxOffset: Double
  ) -> Correction {
    let target = min(questionTop - listTop, maxOffset)
    let there = abs(offset - target) <= 0.5
    return Correction(offset: there ? nil : target, done: measured && there)
  }
}

/// Where the person is reading, for the standard page to open the chat
/// there when the page steps aside.
public enum ReadingPlace: Equatable, Sendable {
  /// At the latest message: both pages open there.
  case end
  /// The message `id`, its top `offset` points below the list's top
  /// (negative: above it).
  case message(id: String, offset: Double)
  /// Inside the message `id`, whose top is above the list's top: how far
  /// through its height the list's top is, from 0 at its top. The two pages
  /// draw one message at different heights, so points would land elsewhere.
  case inside(id: String, fraction: Double)

  /// A message on screen, top to bottom: where its row starts and ends,
  /// and its items (`pieces`) in order.
  public struct Row: Equatable, Sendable {
    public var id: String
    public var top: Double
    public var bottom: Double
    public var pieces: [Piece]
    /// Text received but not drawn yet (an answer still streaming, ahead of
    /// its pace), which the other page draws.
    public var unreleased: Int

    public init(id: String, top: Double, bottom: Double, pieces: [Piece] = [], unreleased: Int = 0) {
      self.id = id
      self.top = top
      self.bottom = bottom
      self.pieces = pieces
      self.unreleased = unreleased
    }
  }

  /// One item of a row: how much text it draws (UTF-16 units, `weight`),
  /// where the layout puts it, and whether that is measured (its cell is on
  /// screen) or an estimate.
  public struct Piece: Equatable, Sendable {
    public var text: Int
    public var top: Double
    public var bottom: Double
    public var measured: Bool

    public init(text: Int, top: Double, bottom: Double, measured: Bool) {
      self.text = text
      self.top = top
      self.bottom = bottom
      self.measured = measured
    }
  }

  /// The first message whose top is on screen, whose place lands the same
  /// in another rendering; failing that (inside one long message), how far
  /// through the one the list's top is in. `listTop` and `listBottom` bound
  /// what shows.
  ///
  /// How far through is read from the text, not from heights: the items of
  /// a long answer that never showed have estimated heights. It is the text
  /// of the items above the one at the list's top, plus that item's text in
  /// the share of its measured height above the list's top, over the row's
  /// text, what is received but not drawn yet included. Without text (a row
  /// of blocks only), by item count the same way.
  public static func choose(
    rows: [Row], listTop: Double, listBottom: Double, atEnd: Bool
  ) -> ReadingPlace? {
    if atEnd { return .end }
    if let shown = rows.first(where: { $0.top >= listTop && $0.top < listBottom }) {
      return .message(id: shown.id, offset: shown.top - listTop)
    }
    let atTop = { (piece: Piece) in piece.measured && piece.top <= listTop && piece.bottom > listTop }
    if let holding = rows.first(where: { $0.pieces.contains(where: atTop) }),
      let index = holding.pieces.firstIndex(where: atTop)
    {
      let piece = holding.pieces[index]
      let within = (listTop - piece.top) / (piece.bottom - piece.top)
      let drawn = holding.pieces.reduce(0) { $0 + $1.text }
      let total = drawn + holding.unreleased
      let fraction =
        drawn > 0
        ? (Double(holding.pieces[..<index].reduce(0) { $0 + $1.text }) + Double(piece.text) * within)
          / Double(total)
        : (Double(index) + within) / Double(holding.pieces.count)
      return .inside(id: holding.id, fraction: fraction)
    }
    guard let holding = rows.first(where: { $0.top < listTop && $0.bottom > listTop }) else {
      return nil
    }
    return .inside(id: holding.id, fraction: (listTop - holding.top) / (holding.bottom - holding.top))
  }

  /// The text an item draws, in UTF-16 units: a question's and a chunk's
  /// words and a header's name; nothing for a block's line, the bar and
  /// the rest.
  public static func weight(_ content: TranscriptItem.Content) -> Int {
    switch content {
    case .question(let text), .chunk(let text, _), .header(let text): text.utf16.count
    default: 0
    }
  }
}

/// What the page does with a refused send's text. Only while the
/// conversation the send was typed in still shows: after a switch the field
/// holds another chat's draft.
public enum SendRecovery {
  public static func putsTextBack(_ reason: NotSent, sameConversation: Bool) -> Bool {
    sameConversation && reason != .chatClosed
  }

  /// The text that goes back into the field: what was `typed`, or, for a
  /// refusal that draws no row (`composerHolds`), the `words` of a
  /// follow-up, which were never typed.
  public static func textBack(
    _ reason: NotSent, typed: String?, words: String, sameConversation: Bool
  ) -> String? {
    guard putsTextBack(reason, sameConversation: sameConversation) else { return nil }
    return typed ?? (reason == .composerHolds ? words : nil)
  }

  /// A refused send's text going back into the field of the chat `chatId`
  /// (nil: a new chat): right after the refusal, or given back by the model
  /// once the chat it was refused in turned out to be its own
  /// (`TranscriptModel.onTextBack`). Flutter's composer keeps the draft and
  /// takes an edit only for the chat it is bound to, which it may reach
  /// after the page shows that chat, and names only once that chat's saved
  /// draft is read. So the text goes in once both the field and the
  /// composer hold that chat, only if its draft is empty (a saved draft
  /// stays, and the text is dropped), and is held until the
  /// composer's echo of the edit (`flutterRevision`) shows it taken; a
  /// refused edit is put again. Never over anything typed since, and not at
  /// all once another conversation shows.
  public struct HeldText: Equatable, Sendable {
    public var text: String
    public var chatId: String?
    /// The model's conversation when it was given back.
    public var conversation: Int

    public enum Now: Equatable, Sendable {
      case wait
      case put(String)
      case drop
      case taken
    }

    /// The page's edit that carried it to Flutter, until Flutter answers.
    public var sentAt: Int?

    public init(text: String, chatId: String?, conversation: Int) {
      self.text = text
      self.chatId = chatId
      self.conversation = conversation
    }

    public func now(
      shownChat: String?, flutterChat: String?, flutterRead: ChatPageFacts.DraftRead,
      flutterDraft: String, flutterRevision: Int,
      pageRevision: Int, conversation shown: Int, field: String
    ) -> Now {
      guard shown == conversation else { return .drop }
      if let sentAt {
        // The person edited since it was put (cleared it, or sent it): the
        // field is theirs, and the text is not put a second time.
        guard pageRevision == sentAt else { return .drop }
        guard flutterRevision >= sentAt else { return .wait }
        if flutterChat == chatId, flutterDraft == text { return .taken }
      }
      // Flutter's composer names a chat only once its saved draft is read.
      // Only into a draft that was read: a read that failed may hide a
      // stored draft, so the text waits for one that succeeds.
      guard shownChat == chatId, flutterChat == chatId, flutterRead == .read else { return .wait }
      // Into an empty draft only: the field holds nothing, or this text
      // still from a put Flutter refused.
      let empty = { (draft: String) in draft.isEmpty || draft == text }
      return empty(flutterDraft) && empty(field) ? .put(text) : .drop
    }
  }
}

/// A send refused while the chat that opened meanwhile could not be read,
/// so whose chat it is cannot be told yet: the model holds its question and
/// text aside, and gives the text back (`TranscriptModel.onTextBack`) only
/// once that chat reads as the send's own, or a new chat shows again.
public struct RefusalHeldAside: Error {
  /// What the services said.
  public let refusal: Error

  public init(_ refusal: Error) { self.refusal = refusal }
}

/// The composer field's height for its text.
public enum ComposerLayout {
  /// The pill's least height (T3 Code's radius 27, twice).
  public static let pillHeight = 54.0
  /// The field's gap to the pill above and below.
  public static let fieldGap = 7.0

  /// `fits` is the text's own height. At least one line, and never less
  /// than fills the pill between its gaps; at most `maxLines`, past which
  /// the field scrolls.
  public static func fieldHeight(
    fits: Double, lineHeight: Double, insets: Double, maxLines: Double
  ) -> (height: Double, scrolls: Bool) {
    let most = (lineHeight * maxLines + insets).rounded(.up)
    let least = max((lineHeight + insets).rounded(.up), pillHeight - 2 * fieldGap)
    return (min(max(fits, least), most), fits > most)
  }
}

/// The composer pill while the app dictates: Cancel where plus was, Done
/// where the microphone was, a level meter where Send was, and the state in
/// the capsule over the pill.
public struct DictationFace: Equatable, Sendable {
  public enum Leading: Equatable, Sendable {
    case plus
    case cancel(enabled: Bool)
  }

  public enum Trailing: Equatable, Sendable {
    case microphone
    case done(enabled: Bool)
    /// The words are being worked out.
    case working
  }

  public enum Primary: Equatable, Sendable {
    case button
    case meter
  }

  public enum Status: Equatable, Sendable {
    case recording
    case transcribing
  }

  public var leading: Leading
  public var trailing: Trailing
  public var primary: Primary
  public var status: Status?

  public init(leading: Leading, trailing: Trailing, primary: Primary, status: Status?) {
    self.leading = leading
    self.trailing = trailing
    self.primary = primary
    self.status = status
  }

  public init(_ dictation: ChatPageFacts.Dictation) {
    switch dictation {
    case .idle:
      self.init(leading: .plus, trailing: .microphone, primary: .button, status: nil)
    case .starting:
      // Nothing is recorded yet: a permission prompt may still be up.
      self.init(leading: .cancel(enabled: true), trailing: .done(enabled: false), primary: .meter, status: nil)
    case .listening:
      self.init(leading: .cancel(enabled: true), trailing: .done(enabled: true), primary: .meter, status: .recording)
    case .transcribing:
      self.init(leading: .cancel(enabled: false), trailing: .working, primary: .meter, status: .transcribing)
    }
  }

  /// How long it has recorded, as "0:07".
  public static func elapsed(_ seconds: TimeInterval) -> String {
    let whole = max(0, Int(seconds.rounded(.down)))
    let rest = whole % 60
    return "\(whole / 60):\(rest < 10 ? "0" : "")\(rest)"
  }
}

/// The size of a chip in the composer's tray strip. A photo's is fixed:
/// its picture says what it is. A file's or a context's name is all that
/// says what it is, so its chip grows with the text size: two lines of the
/// name under the symbol, and wider so a line keeps a readable stretch.
public enum ChipSize {
  public struct Size: Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
      self.width = width
      self.height = height
    }
  }

  /// T3 Code's chip side.
  public static let side = 72.0
  /// The name's size at the largest text sizes: past it the chip would
  /// crowd the pill out of the screen.
  public static let captionCap = 24.0
  /// Room above and below the symbol, its own height, and the gap to the
  /// name.
  static let top = 10.0, symbol = 22.0, gap = 4.0, bottom = 8.0
  static let lineHeight = 1.2
  static let lines = 2.0
  /// A line's width in captions: about ten characters of a name.
  static let widthPerCaption = 6.5

  /// The name's point size for the system's scaled caption size.
  public static func caption(_ scaled: Double) -> Double {
    min(max(scaled, 10), captionCap)
  }

  public static func size(image: Bool, caption: Double) -> Size {
    guard !image else { return Size(width: side, height: side) }
    let height = top + symbol + gap + lines * (caption * lineHeight).rounded(.up) + bottom
    return Size(
      width: max(side, (caption * widthPerCaption).rounded(.up)),
      height: max(side, height.rounded(.up)))
  }

  /// Remove: a 44-point target, centred this far inside the chip's top
  /// trailing corner, so its 22-point disc sits on the chip.
  public static let removeTarget = 44.0
  public static let removeInset = 11.0
  /// The room the row keeps above its chips, after its last one and
  /// between two: as much as Remove's target reaches past a chip, so no
  /// part of it is cut off or under the next chip.
  public static let rowTop = 11.0
  public static let rowTrailing = 11.0
  public static let spacing = 12.0

  /// The strip's one row: as tall as its tallest chip.
  public static func rowHeight(images: [Bool], caption: Double) -> Double {
    images.map { size(image: $0, caption: caption).height }.max() ?? side
  }
}

/// The notices the page says, each once. The page's own wait for an alert,
/// shown only once it can be seen: one that arrives while a picker or an
/// alert is still going away waits for it, so none is lost. The composer's
/// pass over the message box instead ([passing]), with their action, as
/// Flutter's page shows them in a snack bar: nothing takes the keyboard
/// from someone typing.
public struct PageNotices: Equatable, Sendable {
  public struct Notice: Equatable, Sendable {
    public var text: String
    /// A button that does something about it (Retry), and the composer's
    /// notice it comes back with.
    public var action: String?
    public var revision: Int?
    /// The page's conversation it is about (an edit's refusal); nil: any.
    public var conversation: Int?

    public init(text: String, action: String? = nil, revision: Int? = nil, conversation: Int? = nil) {
      self.text = text
      self.action = action
      self.revision = revision
      self.conversation = conversation
    }
  }

  /// The last of the composer's notices taken to be said.
  private var said = 0
  private var waiting: [Notice] = []
  /// The composer's latest notice, passing over the message box until its
  /// time is up, its action is pressed, or a newer one takes its place.
  public private(set) var passing: Notice?
  /// How much longer it passes, counting only time it can be seen: 4 seconds,
  /// as Flutter's snack bar, or 8 with an action, to reach it.
  public private(set) var passingLeft: TimeInterval = 0
  /// The app's chat and the page's conversation it came in.
  private struct From: Equatable, Sendable {
    var chat: String?
    var conversation: Int?
  }
  private var passingFrom: From?

  public init() {}

  /// No alert waits.
  public var isEmpty: Bool { waiting.isEmpty }

  /// The composer's notice `revision`, said once, for the app's `chat` (nil
  /// on a new chat) and the page's `conversation` it came in.
  public mutating func composer(
    _ text: String?, action: String?, revision: Int, chat: String? = nil, conversation: Int? = nil
  ) {
    guard revision > said else { return }
    said = revision
    guard let text else { return }
    passing = Notice(text: text, action: action, revision: revision)
    passingFrom = From(chat: chat, conversation: conversation)
    passingLeft = action == nil ? 4 : 8
  }

  /// The passing notice's action pressed: the revision to hand back, once.
  public mutating func act() -> Int? {
    guard let notice = passing, notice.action != nil else { return nil }
    passing = nil
    return notice.revision
  }

  /// The app shows `chat` in the page's `conversation`. A new chat's notice
  /// is the chat's from the moment it gets its id: New Chat right after it
  /// has none either.
  public mutating func shows(chat: String?, conversation: Int?) {
    if passingFrom?.chat == nil, passingFrom?.conversation == conversation { passingFrom?.chat = chat }
  }

  /// `elapsed` seconds went by: they count only if the notice could be
  /// `seen` (no sheet, picker or alert over the page, the page and the app in
  /// front); VoiceOver on it (`held`) keeps it at least two seconds more;
  /// and it goes when the page shows another chat: the app's `chat` and the
  /// page's `conversation` both changed. Neither alone says so: the counter
  /// moves as the chat shown first opens, and a new chat gets its id on its
  /// first send. True when it went.
  public mutating func passed(
    _ elapsed: TimeInterval, seen: Bool, held: Bool, chat: String? = nil, conversation: Int?
  ) -> Bool {
    guard passing != nil else { return false }
    if let from = passingFrom, let was = from.conversation, let conversation, was != conversation, chat != from.chat {
      passing = nil
      return true
    }
    if held {
      passingLeft = max(passingLeft, 2)
      return false
    }
    guard seen else { return false }
    passingLeft -= elapsed
    guard passingLeft <= 0 else { return false }
    passing = nil
    return true
  }

  /// What the capsule over the message box says.
  public struct Capsule: Equatable, Sendable {
    public var text: String?
    public var action: String?
    /// The composer's sentence, across the page; else a few words, hugged.
    public var wide: Bool
  }

  /// The capsule: the composer's passing notice while it passes, over
  /// dictation's state too (one that comes while dictation records is about
  /// the recording or the draft being lost, and its time runs only while it
  /// shows), else `dictation`'s state, else the chat's `status`.
  public func capsule(dictation: String?, status: String?) -> Capsule {
    if let passing { return Capsule(text: passing.text, action: passing.action, wide: true) }
    return Capsule(text: dictation ?? status, action: nil, wide: false)
  }

  /// One of the page's own, about `conversation` when it is one's only.
  public mutating func page(_ text: String, conversation: Int? = nil) {
    waiting.append(Notice(text: text, conversation: conversation))
  }

  /// The next to say, once nothing is coming or going over the page. One
  /// about a conversation the page no longer shows is dropped unsaid.
  public mutating func next(canPresent: Bool, conversation: Int? = nil) -> Notice? {
    guard canPresent else { return nil }
    while !waiting.isEmpty {
      let notice = waiting.removeFirst()
      if let about = notice.conversation, about != conversation { continue }
      return notice
    }
    return nil
  }
}

/// A web page the app could not read into the chat: its words, and whether
/// another address can still work.
public struct WebPageRefusal: Equatable, Sendable {
  public var words: String
  public var retry: Bool

  public init(words: String, retry: Bool) {
    self.words = words
    self.retry = retry
  }

  /// What the address alert does after the app's answer.
  public enum Next: Equatable, Sendable {
    case done
    /// Asked again with the address kept and these words.
    case askAgain(String)
    /// Closed, with words to say (none: nothing to say).
    case close(String?)
  }

  /// `failed` is said when the app could not be asked.
  public static func next(_ answer: Result<WebPageRefusal?, Error>, failed: String) -> Next {
    switch answer {
    case .success(nil): return .done
    case .success(let refusal?):
      if refusal.retry { return .askAgain(refusal.words) }
      return .close(refusal.words.isEmpty ? nil : refusal.words)
    case .failure: return .askAgain(failed)
    }
  }
}

/// The copies the page's pickers made for the app, in the app's staging
/// folder for picks.
public enum StagedPicks {
  /// In the app's temporary folder; the app owns and cleans it
  /// (`nativePickStagingDirectoryName` in the core).
  public static let directoryName = "conduit-native-picks"

  public static var directory: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
  }

  /// Copies `file` into `folder` under a fresh name ending in `name`; nil
  /// when it cannot.
  public static func copy(_ file: URL, name: String, in folder: URL = directory) -> URL? {
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let safe = name.replacingOccurrences(of: "/", with: "_")
      let target = folder.appendingPathComponent("\(UUID().uuidString.lowercased())-\(safe)")
      try FileManager.default.copyItem(at: file, to: target)
      return target
    } catch {
      return nil
    }
  }

  /// Removes `paths` the app did not take: only copies in the staging
  /// folder, whatever else a path names.
  public static func discard(_ paths: [String], in folder: URL = directory) {
    let root = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
    for path in paths {
      let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
      guard file.path.hasPrefix(root) else { continue }
      try? FileManager.default.removeItem(at: file)
    }
  }
}
