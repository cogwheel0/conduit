import ConduitProtocol
import CoreText
import Foundation

/// An action in a question's long-press menu (the core's
/// `UserMessageAction`), by the name the core gives it.
public enum UserMessageAction: String, Equatable, Sendable {
  case edit, copy, delete
}

/// A question's long-press menu, by the core's rule (`userMessageActions`,
/// held to `message_gates.json`).
public enum QuestionMenu {
  /// In order: Edit, Copy, Delete. None while the question is being edited;
  /// a read-only chat offers Copy only. `allowsEdit`: not a coding agent's
  /// chat; `deletable`: not a LibreChat chat.
  public static func actions(
    editing: Bool, readOnly: Bool, allowsEdit: Bool, deletable: Bool
  ) -> [UserMessageAction] {
    if editing { return [] }
    var actions: [UserMessageAction] = []
    if !readOnly && allowsEdit { actions.append(.edit) }
    actions.append(.copy)
    if !readOnly && deletable { actions.append(.delete) }
    return actions
  }
}

/// An action in an answer's bar (the core's `AssistantFooterAction`), by the
/// id the Message Actions setting and the layout rule know it by.
public enum AnswerAction: String, Equatable, Sendable {
  case copy
  case tts
  case regenerate
  case retry
  case retryWithoutEffort = "retry-without-effort"
  case stopMerge = "stop-merge"
  case merge
  case usage
  case fork
  case hermesBranch = "hermes-branch"
  case hermesUndo = "hermes-undo"
  case share
  case delete
}

/// One action of an answer's bar: whether it is enabled, and for read-aloud
/// whether it shows Stop.
public struct AnswerActionState: Equatable, Sendable {
  public var action: AnswerAction
  public var enabled: Bool
  public var showsStop: Bool

  public init(action: AnswerAction, enabled: Bool = true, showsStop: Bool = false) {
    self.action = action
    self.enabled = enabled
    self.showsStop = showsStop
  }
}

/// What an answer's bar needs to know to choose its actions: the core's
/// `AssistantFooterFacts`, whose comments say what each one means.
public struct FooterFacts: Equatable, Sendable {
  public var responseCompleted = true
  public var uiStreaming = false
  public var rowStreaming = false
  public var chatStreaming = false
  public var readOnly = false
  public var voiceReply = false
  public var allowsRegenerate = true
  public var regenerateAvailable = true
  public var copyAvailable = true
  public var deleteAvailable = true
  public var hasError = false
  public var hasText = true
  public var textLooksLikeError = false
  public var hasMessageId = true
  public var ttsInitialized = true
  public var ttsAvailable = true
  public var ttsActiveHere = false
  public var ttsPlaying = false
  public var preparingTts = false
  public var mergeRunningHere = false
  public var canMerge = false
  public var hasUsageReport = false
  public var canFork = false
  public var hermesBranch = false
  public var hermesUndo = false
  public var previewingVersion = false
  public var hasShareableText = true

  public init(
    responseCompleted: Bool = true, uiStreaming: Bool = false, rowStreaming: Bool = false,
    chatStreaming: Bool = false, readOnly: Bool = false, voiceReply: Bool = false,
    allowsRegenerate: Bool = true, regenerateAvailable: Bool = true, copyAvailable: Bool = true,
    deleteAvailable: Bool = true, hasError: Bool = false, hasText: Bool = true,
    textLooksLikeError: Bool = false, hasMessageId: Bool = true, ttsInitialized: Bool = true,
    ttsAvailable: Bool = true, ttsActiveHere: Bool = false, ttsPlaying: Bool = false,
    preparingTts: Bool = false, mergeRunningHere: Bool = false, canMerge: Bool = false,
    hasUsageReport: Bool = false, canFork: Bool = false, hermesBranch: Bool = false,
    hermesUndo: Bool = false, previewingVersion: Bool = false, hasShareableText: Bool = true
  ) {
    self.responseCompleted = responseCompleted
    self.uiStreaming = uiStreaming
    self.rowStreaming = rowStreaming
    self.chatStreaming = chatStreaming
    self.readOnly = readOnly
    self.voiceReply = voiceReply
    self.allowsRegenerate = allowsRegenerate
    self.regenerateAvailable = regenerateAvailable
    self.copyAvailable = copyAvailable
    self.deleteAvailable = deleteAvailable
    self.hasError = hasError
    self.hasText = hasText
    self.textLooksLikeError = textLooksLikeError
    self.hasMessageId = hasMessageId
    self.ttsInitialized = ttsInitialized
    self.ttsAvailable = ttsAvailable
    self.ttsActiveHere = ttsActiveHere
    self.ttsPlaying = ttsPlaying
    self.preparingTts = preparingTts
    self.mergeRunningHere = mergeRunningHere
    self.canMerge = canMerge
    self.hasUsageReport = hasUsageReport
    self.canFork = canFork
    self.hermesBranch = hermesBranch
    self.hermesUndo = hermesUndo
    self.previewingVersion = previewingVersion
    self.hasShareableText = hasShareableText
  }
}

/// An answer's bar, by the core's rule (`assistantFooterActions`, held to
/// `footer_actions.json`): the actions in the order the bar offers them.
public enum FooterActions {
  public static func choose(
    _ facts: FooterFacts, rejectsReasoningEffort: () -> Bool
  ) -> [AnswerActionState] {
    let isError = facts.hasError || facts.textLooksLikeError
    let blockedByStreaming = facts.uiStreaming && !facts.ttsActiveHere
    let ttsUsable = !facts.ttsInitialized || facts.ttsAvailable
    let showsStop = facts.ttsActiveHere && facts.ttsPlaying
    let showsTts = (showsStop || facts.preparingTts || facts.hasText) && facts.hasMessageId
    let canStartTts = showsTts && !blockedByStreaming && ttsUsable && !facts.preparingTts
    let canRegenerate =
      facts.allowsRegenerate && facts.regenerateAvailable
      && (!facts.chatStreaming || (facts.rowStreaming && facts.responseCompleted))

    var actions = [
      AnswerActionState(action: .copy, enabled: facts.responseCompleted && facts.copyAvailable)
    ]
    if showsTts {
      actions.append(
        .init(action: .tts, enabled: showsStop || canStartTts, showsStop: showsStop || facts.preparingTts))
    }
    if !facts.readOnly && !facts.voiceReply && facts.allowsRegenerate {
      actions.append(.init(action: isError ? .retry : .regenerate, enabled: canRegenerate))
    }
    if isError && canRegenerate && rejectsReasoningEffort() {
      actions.append(.init(action: .retryWithoutEffort))
    }
    if facts.mergeRunningHere {
      actions.append(.init(action: .stopMerge))
    } else if facts.canMerge {
      actions.append(.init(action: .merge))
    }
    if facts.hasUsageReport { actions.append(.init(action: .usage)) }
    if facts.canFork { actions.append(.init(action: .fork)) }
    if facts.hermesBranch && !facts.previewingVersion { actions.append(.init(action: .hermesBranch)) }
    if facts.hermesUndo { actions.append(.init(action: .hermesUndo)) }
    if facts.hasShareableText {
      actions.append(.init(action: .share, enabled: facts.responseCompleted))
    }
    if !facts.readOnly && facts.deleteAvailable { actions.append(.init(action: .delete)) }
    return actions
  }
}

/// How an answer's actions are laid out, by the core's rule
/// (`messageActionLayout`, held to `message_action_layout.json`).
public enum ActionLayout {
  /// The most actions the automatic layout draws inline.
  public static let automaticInline = 3

  /// The setting an action follows: Retry is Regenerate on a failed answer,
  /// and Stop Merging is Merge while a merge runs.
  static func preferenceId(_ id: String) -> String {
    switch id {
    case "retry": "regenerate"
    case "stop-merge": "merge"
    default: id
    }
  }

  /// Share, Delete and the Hermes history actions are never inline in the
  /// automatic layout.
  static func overflowOnly(_ id: String) -> Bool {
    id == "share" || id == "delete" || id.hasPrefix("hermes-")
  }

  /// `available` (by id, in the bar's order) split into inline and More, as
  /// the person's Message Actions setting `preferred` says; nil is the
  /// automatic layout.
  public static func layout(_ available: [String], preferred: [String]?) -> (inline: [String], more: [String]) {
    guard let preferred else {
      let candidates = available.filter { !overflowOnly($0) }
      return (
        Array(candidates.prefix(automaticInline)),
        Array(candidates.dropFirst(automaticInline)) + available.filter(overflowOnly)
      )
    }
    var chosen: [String] = []
    for id in preferred where !chosen.contains(id) { chosen.append(id) }
    let inline = chosen.flatMap { id in available.filter { preferenceId($0) == id } }
    let more = available.filter { !chosen.contains(preferenceId($0)) }
    return (inline, more)
  }
}

/// What the app says about acting on the open chat's messages, beyond what
/// the chat itself says: whether they can be deleted here, the person's
/// Message Actions setting, and the app's read-aloud.
public struct MessageFacts: Equatable, Sendable {
  /// The app's read-aloud, for one answer at a time.
  public enum ReadAloud: Equatable, Sendable {
    case idle
    /// Getting the engine or the audio ready.
    case preparing
    /// Speaking, or paused.
    case speaking
    case failed
  }

  /// Not a LibreChat chat (`chatMessagesDeletable`).
  public var deletes: Bool
  /// Settings › Chats › Message Actions: the ids drawn inline, in order;
  /// nil for the automatic layout.
  public var inlineActions: [String]?
  /// The answer read aloud (a response's bar owner), and how.
  public var readAloudMessageId: String?
  public var readAloud: ReadAloud
  /// The app's speech engine can read (or has not been asked yet).
  public var readAloudUsable: Bool
  /// The question being edited in the composer.
  public var editing: String?

  public init(
    deletes: Bool = true, inlineActions: [String]? = nil, readAloudMessageId: String? = nil,
    readAloud: ReadAloud = .idle, readAloudUsable: Bool = true, editing: String? = nil
  ) {
    self.deletes = deletes
    self.inlineActions = inlineActions
    self.readAloudMessageId = readAloudMessageId
    self.readAloud = readAloud
    self.readAloudUsable = readAloudUsable
    self.editing = editing
  }
}

/// An answer's bar as the page draws it: the actions it serves, by the
/// core's rule, split by the person's setting into inline and More.
public struct BarActions: Equatable, Sendable {
  public var inline: [AnswerActionState] = []
  public var more: [AnswerActionState] = []

  public init(inline: [AnswerActionState] = [], more: [AnswerActionState] = []) {
    self.inline = inline
    self.more = more
  }

  /// The rule's actions for `facts`, laid out as `preferred` says.
  /// `rejectsReasoningEffort`: the core read the answer's error as the
  /// model refusing the effort sent (`ChatMessageDto.refusedEffort`).
  public static func choose(
    _ facts: FooterFacts, preferred: [String]?, rejectsReasoningEffort: Bool = false
  ) -> BarActions {
    let states = FooterActions.choose(facts, rejectsReasoningEffort: { rejectsReasoningEffort })
    let layout = ActionLayout.layout(states.map(\.action.rawValue), preferred: preferred)
    func pick(_ ids: [String]) -> [AnswerActionState] {
      ids.compactMap { id in states.first { $0.action.rawValue == id } }
    }
    return BarActions(inline: pick(layout.inline), more: pick(layout.more))
  }
}

extension ChatMessageDto {
  /// Whether the answer drawn (`version`, or the message itself) failed on
  /// the reasoning effort it was sent, as the core read it.
  func refusedEffort(version: Int?) -> Bool {
    guard let version, versions.indices.contains(version) else { return retryWithoutEffort }
    return versions[version].retryWithoutEffort
  }
}

/// Whether the Stop over the composer shows: whenever the app reads aloud,
/// as Flutter's playback bar does over its composer. The answer's own Stop
/// can be scrolled away, or gone while a Regenerate rewrites the answer
/// under the reading.
public enum ReadingStop {
  public static func showsOverComposer(_ readAloud: MessageFacts.ReadAloud) -> Bool {
    readAloud == .preparing || readAloud == .speaking
  }
}

/// What an answer's bar keeps inline at its width: the actions the person
/// put inline as far as they fit, in order, the trailing ones moving into
/// More first. When not even the sources capsule fits beside the pager and
/// More, it moves into More too (More lists the sources), and the room it
/// leaves goes to the actions again. The pager and More always stay.
public enum ActionFit {
  public struct Fit: Equatable, Sendable {
    /// How many of the inline actions stay inline, from the first.
    public var inline: Int
    public var sourcesInline: Bool

    public init(inline: Int, sourcesInline: Bool) {
      self.inline = inline
      self.sourcesInline = sourcesInline
    }
  }

  /// `inline` are the inline actions' widths, `sources` the capsule's (nil
  /// without one), `fixed` what always stays (the pager, More and the gaps),
  /// `available` the bar's width.
  public static func fit(inline: [Double], sources: Double?, fixed: Double, available: Double) -> Fit {
    func kept(from start: Double) -> Int {
      var used = start
      var kept = 0
      while kept < inline.count, used + inline[kept] <= available {
        used += inline[kept]
        kept += 1
      }
      return kept
    }
    if let sources, fixed + sources <= available {
      return Fit(inline: kept(from: fixed + sources), sourcesInline: true)
    }
    return Fit(inline: kept(from: fixed), sourcesInline: false)
  }

  /// The width `text` takes on one line with `attributes` (its font), as
  /// a label needs it: what the pager's count is fitted at.
  public static func lineWidth(_ text: String, attributes: [NSAttributedString.Key: Any]) -> Double {
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    return CTLineGetTypographicBounds(line, nil, nil, nil).rounded(.up)
  }
}
