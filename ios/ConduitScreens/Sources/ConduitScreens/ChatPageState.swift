import ConduitStrings
import Foundation

/// What Flutter tells the native chat page of the app's open chat: what its
/// own top bar works out, and how the page looks.
public struct ChatPageFacts: Equatable, Sendable {
  /// What the top bar offers in the temporary switch's place (the core's
  /// `chatBarActions`).
  public enum TemporaryAction: Equatable, Sendable {
    case none
    /// The switch; `temporary` is its state.
    case toggle
    /// Save Chat: the temporary chat with messages becomes a stored one.
    case save
  }

  /// Nil on a new chat.
  public var chatId: String?
  /// Nil while the chat has none.
  public var title: String?
  /// The model pill's label.
  public var model: String
  public var showsModel: Bool
  public var readOnly: Bool
  public var temporary: Bool
  public var hermes: Bool
  /// An answer is streaming: the message box's fallback before the core's
  /// state comes, and the page's own idle checks.
  public var answering: Bool
  /// One is being written, for the bar's "Responding": `answering` less an
  /// answer waiting in the outbox (the core's `isChatRespondingProvider`).
  public var responding: Bool
  /// The top bar's temporary switch or Save Chat, as Flutter's bar has it;
  /// `temporaryActionEnabled` false while the switch cannot change the
  /// chat any more (its first message is on its way), or a save runs.
  public var temporaryAction: TemporaryAction
  public var temporaryActionEnabled: Bool
  /// The top bar offers Computer: the chosen terminal has a desktop or a
  /// browser.
  public var computer: Bool
  /// The top bar offers New Chat: there is a chat or a message to leave.
  public var showsNewChat: Bool
  public var rightToLeft: Bool
  public var languageTag: String?
  /// ARGB.
  public var pageColor: UInt32
  public var pageTextColor: UInt32
  /// What Flutter's composer holds for `draftChatId` (nil: a new chat),
  /// and the last of the page's own edits it has taken (`SharedDraft`).
  public var draft: String
  public var draftChatId: String?
  public var draftRead: DraftRead
  public var draftRevision: Int
  /// What Flutter's composer knows of `draftChatId`'s draft.
  public enum DraftRead: Equatable, Sendable {
    /// Nothing told yet for the chat shown: its saved draft may still be
    /// read, and would replace what is typed before.
    case unknown
    /// Its saved draft was read: `draft` is it.
    case read
    /// Its read failed: the field is the person's own; a stored draft may
    /// still exist.
    case unread
  }
  /// Return on a hardware keyboard sends.
  public var sendOnEnter: Bool
  /// Answers can be regenerated and questions edited: not a coding
  /// agent's chat.
  public var regenerates: Bool
  /// Messages can be deleted here: not a LibreChat chat's.
  public var deletes: Bool
  /// The answer actions the person put inline, in order; nil for the
  /// automatic layout.
  public var inlineActions: [String]?
  /// The answer the app reads aloud, and how.
  public var readAloudMessageId: String?
  public var readAloud: MessageFacts.ReadAloud
  /// The app's speech can read (or has not been asked to yet).
  public var readAloudUsable: Bool
  /// The app's dictation in the composer.
  public var dictation: Dictation
  public enum Dictation: Equatable, Sendable {
    case idle
    /// Getting the engine, the permissions and the recording ready.
    case starting
    case listening
    /// Stopped; the server engine works out the words.
    case transcribing
  }
  /// A passing notice Flutter's composer would show under the page: said
  /// once per `composerNoticeRevision`.
  public var composerNotice: String?
  public var composerNoticeRevision: Int
  /// What the notice offers to do about it (Retry, Open Settings), as its
  /// button's label.
  public var composerNoticeAction: String?
  /// The composer's plus offers something (its panel lists anything); nil
  /// until the app has said.
  public var attachOffered: Bool?
  /// The composer's tray: its files and context, as the chips show them.
  public var tray: [TrayItem]
  /// The app's attach generation a pasted image is taken for: it moves on
  /// with each chat, model and New Chat. Nil where no pasted image is
  /// taken (the chat's model reads none).
  public var pasteOwner: Int?
  public struct TrayItem: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
      case pending
      case uploading
      case completed
      case failed
    }
    /// Names it to the services and in a removal.
    public var key: String
    public var name: String
    public var size: Int?
    public var image: Bool
    /// Context (a web page, a knowledge base), not a file.
    public var context: Bool
    public var status: Status
    /// While uploading: 0 to 100.
    public var progress: Int?
    /// Why it failed, in the standard card's words.
    public var error: String?
    /// A local image's file, for its thumbnail.
    public var thumbnailPath: String?

    public init(
      key: String, name: String, size: Int? = nil, image: Bool = false, context: Bool = false,
      status: Status, progress: Int? = nil, error: String? = nil, thumbnailPath: String? = nil
    ) {
      self.key = key
      self.name = name
      self.size = size
      self.image = image
      self.context = context
      self.status = status
      self.progress = progress
      self.error = error
      self.thumbnailPath = thumbnailPath
    }
  }
  /// The panel's switches that are on (web search, a tool…): shown in the
  /// pill, each turned off by a tap.
  public var activeSwitches: [ActiveSwitch]
  public struct ActiveSwitch: Equatable, Sendable {
    /// The panel's action id.
    public var id: String
    public var label: String
    /// An SF Symbol name.
    public var symbol: String

    public init(id: String, label: String, symbol: String) {
      self.id = id
      self.label = label
      self.symbol = symbol
    }
  }

  public init(
    chatId: String? = nil, title: String? = nil, model: String = "", showsModel: Bool = true,
    readOnly: Bool = false, temporary: Bool = false, hermes: Bool = false,
    answering: Bool = false, responding: Bool? = nil, temporaryAction: TemporaryAction = .none,
    temporaryActionEnabled: Bool = true, computer: Bool = false, showsNewChat: Bool = true,
    rightToLeft: Bool = false, languageTag: String? = nil,
    pageColor: UInt32 = 0xFFFF_FFFF, pageTextColor: UInt32 = 0xFF00_0000,
    draft: String = "", draftChatId: String? = nil, draftRead: DraftRead = .unknown, draftRevision: Int = 0,
    sendOnEnter: Bool = false, regenerates: Bool = true, deletes: Bool = true,
    inlineActions: [String]? = nil, readAloudMessageId: String? = nil,
    readAloud: MessageFacts.ReadAloud = .idle, readAloudUsable: Bool = true,
    dictation: Dictation = .idle, composerNotice: String? = nil, composerNoticeRevision: Int = 0,
    composerNoticeAction: String? = nil, attachOffered: Bool? = nil, tray: [TrayItem] = [], activeSwitches: [ActiveSwitch] = [],
    pasteOwner: Int? = nil
  ) {
    self.chatId = chatId
    self.title = title
    self.model = model
    self.showsModel = showsModel
    self.readOnly = readOnly
    self.temporary = temporary
    self.hermes = hermes
    self.answering = answering
    self.responding = responding ?? answering
    self.temporaryAction = temporaryAction
    self.temporaryActionEnabled = temporaryActionEnabled
    self.computer = computer
    self.showsNewChat = showsNewChat
    self.rightToLeft = rightToLeft
    self.languageTag = languageTag
    self.pageColor = pageColor
    self.pageTextColor = pageTextColor
    self.draft = draft
    self.draftChatId = draftChatId
    self.draftRead = draftRead
    self.draftRevision = draftRevision
    self.sendOnEnter = sendOnEnter
    self.regenerates = regenerates
    self.deletes = deletes
    self.inlineActions = inlineActions
    self.readAloudMessageId = readAloudMessageId
    self.readAloud = readAloud
    self.readAloudUsable = readAloudUsable
    self.dictation = dictation
    self.composerNotice = composerNotice
    self.composerNoticeRevision = composerNoticeRevision
    self.composerNoticeAction = composerNoticeAction
    self.attachOffered = attachOffered
    self.tray = tray
    self.activeSwitches = activeSwitches
    self.pasteOwner = pasteOwner
  }
}

extension ChatPageFacts {
  /// The facts with the composer's own left out (the shared draft, the
  /// dictation, its notices): what the bar and the list show.
  var withoutDraft: ChatPageFacts {
    var facts = self
    facts.draft = ""
    facts.draftChatId = nil
    facts.draftRead = .unknown
    facts.draftRevision = 0
    facts.dictation = .idle
    facts.composerNotice = nil
    facts.composerNoticeRevision = 0
    facts.composerNoticeAction = nil
    facts.attachOffered = nil
    facts.tray = []
    facts.activeSwitches = []
    facts.pasteOwner = nil
    return facts
  }
}

/// What the native chat page shows, worked out from its facts: the words
/// and the choices its view puts on screen.
public struct ChatPageContent: Equatable, Sendable {
  /// The bar's title: the chat's, "New Chat" before one starts, "Untitled"
  /// for a chat without one.
  public var title: String
  /// The model the bar shows and lets the person change; nil where Flutter's
  /// bar hides the pill (a Hermes bot, a single-agent Hermes-only setup).
  public var model: String?
  /// What VoiceOver says of the model button.
  public var modelAccessibilityLabel: String?
  /// The chat's state in words (temporary, read-only, Hermes, answering),
  /// or nil when none applies.
  public var status: String?
  public var stepAside: String
  public var rightToLeft: Bool
  /// The page is dark: its colour is nearer black than white.
  public var dark: Bool

  public init(_ facts: ChatPageFacts, strings: ConduitStrings) {
    let title = facts.title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    if let title, !title.isEmpty {
      self.title = title
    } else {
      self.title = facts.chatId == nil ? strings.newChat : strings.untitled
    }
    model = facts.showsModel && !facts.model.isEmpty ? facts.model : nil
    modelAccessibilityLabel = model.map { "\(strings.chooseModel): \($0)" }
    let states = [
      facts.temporary ? strings.temporaryChat : nil,
      facts.readOnly ? strings.readOnly : nil,
      facts.hermes ? strings.sidebarHermesTab : nil,
      facts.responding ? strings.chatComparisonSlotResponding : nil,
    ].compactMap { $0 }
    status = states.isEmpty ? nil : states.joined(separator: " · ")
    stepAside = strings.nativeChatPageStepAside
    rightToLeft = facts.rightToLeft
    dark = Self.luminance(facts.pageColor) < 0.5
  }

  /// Relative luminance of an ARGB colour, by the sRGB rule.
  static func luminance(_ argb: UInt32) -> Double {
    func channel(_ shift: UInt32) -> Double {
      let value = Double((argb >> shift) & 0xFF) / 255
      return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
  }
}

/// What the native chat page shows over its transcript, by the model's
/// status, whether it has rows, and whether the list has landed at its end
/// and shows.
public enum TranscriptOverlay: Equatable, Sendable {
  case none
  case loading
  /// A new chat, or a chat with nothing in it: the empty state over the
  /// composer.
  case newChat
  /// The chat could not be read: Retry, or the standard page.
  case failed

  public static func choose(
    status: TranscriptModel.Status, hasRows: Bool, landed: Bool, olderRemain: Bool = false
  ) -> Self {
    // Whether the transcript shows decides it, not whether rows exist: live
    // rows can arrive before the first read, which may then fail.
    switch status {
    case .starting, .loading: landed ? .none : .loading
    // A question sent from the page shows before the chat it makes is read.
    case .newChat: hasRows ? .none : .newChat
    case .failed: landed ? .none : .failed
    case .ready: hasRows || olderRemain ? .none : .newChat
    }
  }
}

/// Whether the native chat page shows its jump-to-latest button, by how
/// far the list is from its end: shown past 48 points, hidden under 12, and
/// as it was between (Flutter's page's numbers), so it does not flicker at
/// one edge.
public enum JumpToLatest {
  public static let showPast = 48.0
  public static let hideUnder = 12.0

  public static func shows(distanceFromEnd distance: Double, showing: Bool) -> Bool {
    if distance > showPast { return true }
    if distance < hideUnder { return false }
    return showing
  }
}

/// Whether a drag on the native chat page opens the drawer, as a drag from
/// anywhere opens Flutter's sidebar: a sideways drag toward open (to the
/// right, or to the left right to left), not in a text field, and not where
/// something under the finger still scrolls that way, which keeps it.
public enum ChatPagePanGate {
  /// A scroller under the finger that scrolls sideways: how far it can still
  /// move its content as a finger moving right, and one moving left, would.
  public struct Scroller: Equatable, Sendable {
    public var fingerRight: Double
    public var fingerLeft: Double

    public init(fingerRight: Double, fingerLeft: Double) {
      self.fingerRight = fingerRight
      self.fingerLeft = fingerLeft
    }
  }

  /// Less room than this is a scroller at its end.
  static let room = 0.5

  public static func opensDrawer(
    velocityX: Double, velocityY: Double, rightToLeft: Bool, inTextField: Bool,
    scrollers: [Scroller]
  ) -> Bool {
    guard !inTextField, abs(velocityX) > abs(velocityY) else { return false }
    let fingerRight = velocityX > 0
    guard fingerRight != rightToLeft else { return false }
    return !scrollers.contains { (fingerRight ? $0.fingerRight : $0.fingerLeft) > room }
  }
}
