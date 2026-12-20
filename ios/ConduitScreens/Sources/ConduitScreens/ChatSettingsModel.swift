import ConduitProtocol
import ConduitStrings
import Foundation

/// The native page's Chat Settings: the form `chatSettings.get` describes
/// for the chat the page shows, checked as the person edits
/// (`chatSettings.check`) and saved (`chatSettings.save`). Every rule (what
/// may be edited, how a value reads, what a save writes) is the core's; this
/// holds what the fields hold and sends it back.
///
/// The app's new chat has no id yet: its settings are the ones the app
/// keeps for its first message (`openChat`), which the services refuse
/// (`conflict`) once that message is on its way or another chat is open.
///
/// Every call is for the owner the sheet opened for: the chat, the page's
/// conversation and the account. A reply after the page shows another one
/// changes nothing, and a second Save while one is out sends nothing.
@MainActor
public final class ChatSettingsModel {
  public struct Owner: Equatable, Sendable {
    public var chatId: String?
    public var conversation: Int
    var accounts: Int
  }

  public enum Phase: Equatable, Sendable {
    case loading
    case ready
    case loadFailed
  }

  /// Why a save did not go, by the services' refusal.
  public enum Failure: Equatable, Sendable {
    /// The chat or account changed (`conflict`, `sessionExpired`): for the
    /// new chat, its first message is on its way.
    case ownerChanged
    /// The account may not change what was sent (`unauthorized`).
    case locked
    /// The editor is not offered here any more (`unsupported`: Advanced went
    /// off, or the chat's model is not an Open WebUI one).
    case notEditable
    /// Offline, or anything else.
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)

    public init(_ error: Error) {
      if let refusal = AlwaysRefusal(error) {
        self = .refused(refusal)
        return
      }
      switch (error as? RpcError)?.code {
      case .conflict?, .sessionExpired?: self = .ownerChanged
      case .unauthorized?: self = .locked
      case .unsupported?: self = .notEditable
      default: self = .failed
      }
    }

    public func words(_ strings: ConduitStrings) -> String {
      switch self {
      case .ownerChanged: strings.chatSettingsOwnerChanged
      case .locked: strings.chatSettingsParametersLocked
      case .notEditable, .failed: strings.errorMessage
      case .refused(let refusal): refusal.words(strings)
      }
    }
  }

  public enum SaveOutcome: Equatable, Sendable {
    /// Written: the sheet closes.
    case saved
    /// Not written (errors marked, or a refusal said): the sheet stays.
    case kept
    /// Nothing sent, or answered once the owner had gone.
    case ignored
  }

  public private(set) var phase: Phase = .loading
  /// Set with `.loadFailed` when the form was refused by Always.
  public private(set) var loadRefusal: AlwaysRefusal?
  public private(set) var state: ChatSettingsState?
  /// Every field the form shows, as the person holds it.
  public private(set) var edits: [ChatSettingFieldEdit] = []
  /// The core's verdict on each field, from the last check or save.
  public private(set) var errors: [String: ChatSettingError] = [:]
  public private(set) var saving = false
  /// Turn On Advanced is out, through the form's reload.
  public private(set) var enabling = false
  public private(set) var failure: Failure?
  public let owner: Owner

  /// Something shown changed.
  public var onChange: (() -> Void)?
  /// The account changed, or the page moved on: the sheet closes.
  public var onOwnerGone: (() -> Void)?

  private let client: ScreenHostClient
  private let current: () -> (chatId: String?, conversation: Int)
  private let sleep: @Sendable (Duration) async -> Void
  private var watching: AnyObject?
  private var accounts = 0
  private var loaded: [ChatSettingFieldEdit] = []
  private var loads = 0
  /// Edits counted: a check answers only for the edit it was sent for.
  private var checks = 0

  /// How long the form waits after an edit before the core checks it.
  static let checkDelay: Duration = .milliseconds(300)

  public init(
    client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int),
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.client = client
    self.current = current
    self.sleep = sleep
    let now = current()
    owner = Owner(chatId: now.chatId, conversation: now.conversation, accounts: 0)
    watching = client.watch { [weak self] event in
      guard let self, case .event(_, .success(.accountsChanged)) = event else { return }
      self.accounts += 1
      self.onOwnerGone?()
    }
  }

  /// The page still shows the chat, conversation and account it opened for.
  public var owns: Bool {
    let now = current()
    return now.chatId == owner.chatId && now.conversation == owner.conversation && accounts == owner.accounts
  }

  /// The editor, or (Advanced off, a locked account) what applies.
  public var editing: Bool { state?.entry == .editor }

  public var dirty: Bool { edits != loaded }

  public var canEdit: Bool { (state?.canEditSystemPrompt ?? false) || (state?.canEditParameters ?? false) }

  public var canSave: Bool { saveable && owns }

  private var saveable: Bool { phase == .ready && editing && !saving && dirty && errors.isEmpty && canEdit }

  /// Reset All would change something: a field the account may change holds
  /// a value of its own.
  public var canResetAll: Bool {
    guard phase == .ready, editing, !saving, let state else { return false }
    return edits.contains { resettable($0, state) }
  }

  private func resettable(_ edit: ChatSettingFieldEdit, _ state: ChatSettingsState) -> Bool {
    let allowed = edit.key == state.systemPrompt.key ? state.canEditSystemPrompt : state.canEditParameters
    return allowed && (edit.mode != .inherit || !edit.text.isEmpty)
  }

  public var canTurnOnAdvanced: Bool {
    phase == .ready && !editing && !saving && !enabling && canEdit && state?.advanced == false
  }

  public func edit(_ key: String) -> ChatSettingFieldEdit? { edits.first { $0.key == key } }

  /// The app's new chat goes as `openChat`, never with a draft of its own.
  private var newChat: Bool { owner.chatId == nil }

  public func load() async {
    guard owns else { return }
    loads += 1
    let load = loads
    phase = .loading
    onChange?()
    do {
      let state = try await client.call(
        Methods.ChatSettingsGet.self, ChatSettingsQuery(chatId: owner.chatId, openChat: newChat))
      guard load == loads, owns else { return }
      adopt(state)
    } catch {
      sheetLog.error("chat-settings-load-failed \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      guard load == loads, owns else { return }
      phase = .loadFailed
      loadRefusal = AlwaysRefusal(error)
    }
    onChange?()
  }

  private func adopt(_ state: ChatSettingsState) {
    self.state = state
    let fields = [state.systemPrompt] + state.parameters
    edits = fields.map { ChatSettingFieldEdit(key: $0.key, mode: $0.mode, text: $0.text) }
    loaded = edits
    errors = Self.errors(state)
    failure = nil
    loadRefusal = nil
    phase = .ready
  }

  private static func errors(_ state: ChatSettingsState) -> [String: ChatSettingError] {
    var errors: [String: ChatSettingError] = [:]
    for field in [state.systemPrompt] + state.parameters {
      if let error = field.error { errors[field.key] = error }
    }
    return errors
  }

  /// The person changed `key`: typed (custom), picked a value, or chose
  /// one of the defaults (its text emptied).
  public func set(_ key: String, mode: ChatSettingMode, text: String = "") {
    guard owns else { return ownerGone() }
    guard phase == .ready, editing, !saving, let index = edits.firstIndex(where: { $0.key == key }) else {
      return
    }
    let text = mode == .custom ? text : ""
    guard edits[index].mode != mode || edits[index].text != text else { return }
    edits[index].mode = mode
    edits[index].text = text
    edited()
  }

  /// Reset All: everything the account may change goes back to its default.
  public func resetAll() {
    guard owns else { return ownerGone() }
    guard canResetAll, let state else { return }
    for index in edits.indices where resettable(edits[index], state) {
      edits[index] = ChatSettingFieldEdit(key: edits[index].key, mode: .inherit)
    }
    edited()
  }

  private func edited() {
    failure = nil
    checks += 1
    let check = checks
    let sent = request()
    onChange?()
    Task { [weak self] in
      guard let self else { return }
      await self.sleep(Self.checkDelay)
      guard check == self.checks, self.owns, !self.saving else { return }
      let result = try? await self.client.call(Methods.ChatSettingsCheck.self, sent)
      guard check == self.checks, self.owns, !self.saving else { return }
      // A check that could not run holds nothing against the fields: Save
      // asks the core, which checks again.
      self.errors = result.map(Self.errors) ?? [:]
      self.onChange?()
    }
  }

  /// Only what the person changed: the services apply every field sent
  /// over the row as it is now, so a value synced under the open sheet is
  /// never written back (as Flutter's sheet sends its own patch only).
  private func request() -> ChatSettingsEdit {
    ChatSettingsEdit(
      chatId: owner.chatId, fields: zip(edits, loaded).filter { $0 != $1 }.map(\.0), openChat: newChat)
  }

  /// Saves the form. While it is out the form takes no edits and a second
  /// Save sends nothing.
  public func save() async -> SaveOutcome {
    guard saveable else { return .ignored }
    guard owns else {
      ownerGone()
      return .ignored
    }
    saving = true
    failure = nil
    // A check on its way answers for the fields before this save.
    checks += 1
    let sent = edits
    onChange?()
    defer {
      saving = false
      onChange?()
    }
    do {
      let state = try await client.call(Methods.ChatSettingsSave.self, request())
      // The answer was for the owner that has gone: nothing of it is taken.
      guard owns else {
        ownerGone()
        return .ignored
      }
      guard state.saved else {
        errors = Self.errors(state)
        return .kept
      }
      loaded = sent
      return .saved
    } catch {
      sheetLog.error("chat-settings-save-failed \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      guard owns else {
        ownerGone()
        return .ignored
      }
      failure = Failure(error)
      return .kept
    }
  }

  /// The page moved on under a sheet it did not close (a question disowned
  /// while the same chat shows): the sheet has nothing left it can do, and
  /// closes as it does for another chat or account.
  private func ownerGone() {
    onOwnerGone?()
  }

  /// Turn On Advanced to Change Them: Settings › Chat › Advanced, then the
  /// form again, which is the editor where the account may edit.
  public func turnOnAdvanced() async {
    guard canTurnOnAdvanced, owns else { return }
    // Through the reload: a second tap would load the editor again over
    // what is typed into it meanwhile.
    enabling = true
    onChange?()
    defer {
      enabling = false
      onChange?()
    }
    do {
      _ = try await client.call(Methods.SettingsSet.self, AppSettingsPatch(advancedFeaturesEnabled: true))
    } catch {
      sheetLog.error("chat-settings-advanced-failed")
      guard owns else { return }
      failure = AlwaysRefusal(error).map { .refused($0) } ?? .failed
      onChange?()
      return
    }
    await load()
  }
}

/// The words of Chat Settings, as Flutter's sheet and the Mac's have them.
enum ChatSettingsWords {
  static func label(_ key: String, _ strings: ConduitStrings) -> String {
    switch key {
    case "system": strings.chatSettingsSystemPrompt
    case "temperature": strings.chatSettingTemperature
    case "top_p": strings.chatSettingTopP
    case "top_k": strings.chatSettingTopK
    case "min_p": strings.chatSettingMinP
    case "frequency_penalty": strings.chatSettingFrequencyPenalty
    case "presence_penalty": strings.chatSettingPresencePenalty
    case "max_tokens": strings.chatSettingMaxTokens
    case "seed": strings.chatSettingSeed
    case "stop": strings.chatSettingStop
    case "reasoning_effort": strings.reasoningEffort
    case "function_calling": strings.chatSettingFunctionCalling
    case "format": strings.chatSettingResponseFormat
    default: key
    }
  }

  /// A choice's value in words; an unknown one as it is.
  static func choice(_ key: String, _ value: String, _ strings: ConduitStrings) -> String {
    switch (key, value) {
    case ("reasoning_effort", "low"): strings.reasoningEffortLow
    case ("reasoning_effort", "medium"): strings.reasoningEffortMedium
    case ("reasoning_effort", "high"): strings.reasoningEffortHigh
    case ("reasoning_effort", "light"): strings.reasoningEffortLight
    case ("reasoning_effort", "moderate"): strings.reasoningEffortModerate
    case ("reasoning_effort", "deep"): strings.reasoningEffortDeep
    case ("reasoning_effort", "minimal"): strings.reasoningEffortMinimal
    case ("reasoning_effort", "xhigh"): strings.reasoningEffortExtraHigh
    case ("reasoning_effort", "max"): strings.reasoningEffortMaximum
    case ("reasoning_effort", "none"): strings.reasoningEffortNone
    case ("function_calling", "native"): strings.chatSettingFunctionCallingNative
    case ("function_calling", "legacy"): strings.chatSettingFunctionCallingLegacy
    default: value
    }
  }

  /// The model's own default: Automatic for the reasoning effort.
  static func modelDefault(_ key: String, _ strings: ConduitStrings) -> String {
    key == "reasoning_effort" ? strings.ollamaThinkingAutomatic : strings.chatSettingsModelDefault
  }

  static func error(_ error: ChatSettingError, _ field: ChatSettingField?, _ strings: ConduitStrings) -> String {
    switch error {
    case .required: return strings.chatSettingErrorRequired
    case .notANumber: return strings.chatSettingErrorNotANumber
    case .notAWholeNumber: return strings.chatSettingErrorNotAWholeNumber
    case .outOfRange:
      if let min = field?.min, let max = field?.max {
        return strings.chatSettingErrorRange(min: number(min), max: number(max))
      }
      return strings.chatSettingErrorMinimum(min: number(field?.min ?? 0))
    case .notJson: return strings.chatSettingErrorNotJson
    case .notAChoice, .unknown: return strings.chatSettingErrorNotAChoice
    }
  }

  private static func number(_ value: Double) -> String {
    value == value.rounded() ? String(Int(value)) : String(value)
  }
}
