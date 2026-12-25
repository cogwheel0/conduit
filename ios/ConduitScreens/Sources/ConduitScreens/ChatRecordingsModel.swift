import ConduitProtocol
import Foundation

/// The saved recordings of the draft of the chat the page shows
/// (`recordings.*` with `openChat`, so a new chat in a folder has its own):
/// what Flutter's composer saved when a dictation's audio was kept but not
/// turned into text, with what can be done with each one.
///
/// Every call is for the page's owner when it began: the transcript's
/// conversation and the account. A reply once the page shows another
/// conversation or account changes nothing, and a second press while a call
/// for the same recording is out sends nothing.
@MainActor
public final class ChatRecordingsModel {
  /// What a call acts for.
  public struct Owner: Equatable, Sendable {
    public var conversation: Int
    public var accounts: Int
  }

  /// What went wrong, as the line says it.
  public enum Problem: Equatable, Sendable {
    /// The core's: the capture was cut short, or it was not turned into
    /// text. Also the page's own when the read that checks a transcription's
    /// words failed.
    case capture, transcription
    /// The page's own: Export or Discard failed here.
    case export, discard
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  /// Whether the app's open chat is temporary, which keeps no recordings.
  private let temporary: () -> Bool
  private var token: AnyObject?
  private var changes: AccountChanges?
  private var accounts: Int { changes?.count ?? 0 }
  /// The draft's list, for the account and chat it was read for. The
  /// draft is the chat's whatever the transcript's conversation counter
  /// (it moves when the page first opens the chat it already names), so
  /// only what goes into the field checks that.
  private var held: (list: RecordingList, accounts: Int, chatId: String?, temporary: Bool)?
  /// Lists taken: a result counts only against one taken after it arrived.
  private var taken = 0
  /// Reads started: a reply older than the newest read is dropped.
  private var reads = 0
  /// Recordings with a call out.
  private var calls: Set<String> = []
  /// The recording being transcribed, whose line shows it working.
  public private(set) var transcribing: String?
  /// The page's own Export or Discard failure, and the newest
  /// `failureNoted` seen when it happened: a failure noted after it is newer
  /// and shows instead.
  private var local: (problem: Problem, id: String, after: Int, owner: Owner)?
  /// The largest `failureNoted` the lists of this account's chat have shown:
  /// each draft's store counts its own, so another chat's says nothing.
  private var seenNoted = 0
  /// Why Transcribe on Device cannot run here, from `dictation.status`.
  public private(set) var localUnavailable: LocalTranscriptionUnavailable?
  /// Something shown changed.
  public var onChange: (() -> Void)?

  public init(
    client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int),
    temporary: @escaping () -> Bool = { false }
  ) {
    self.client = client
    self.current = current
    self.temporary = temporary
    changes = AccountChanges(client) { [weak self] in self?.accountChanged() }
    token = client.watch { [weak self] event in self?.take(event) }
  }

  private var owner: Owner { Owner(conversation: current().conversation, accounts: accounts) }

  /// The draft's recordings, oldest first; none until read for the chat
  /// shown, and none for a chat that keeps none (temporary, read-only).
  public var recordings: [RecordingDto] {
    guard let held, !temporary(), !held.temporary, held.accounts == accounts, held.chatId == current().chatId,
      held.list.stored
    else { return [] }
    return held.list.recordings
  }

  /// What the line's error says, and for which recording: the newer of the
  /// page's own failure and the core's failure noted last among the draft's
  /// recordings (Flutter's row has the same rule). Nothing while a
  /// transcription runs.
  public var problem: (id: String, problem: Problem)? {
    guard transcribing == nil else { return nil }
    let newest = recordings.filter { $0.failure != nil }.max { ($0.failureNoted ?? 0) < ($1.failureNoted ?? 0) }
    if let local, local.owner == owner, recordings.contains(where: { $0.id == local.id }),
      (newest?.failureNoted ?? 0) <= local.after
    {
      return (local.id, local.problem)
    }
    guard let newest, let failure = newest.failure else { return nil }
    switch failure {
    case .capture: return (newest.id, .capture)
    case .transcription, .unknown: return (newest.id, .transcription)
    }
  }

  /// Whether the app's facts changing from `old` to `new` reads the draft's
  /// recordings again: the core says nothing of a change itself.
  public static func rereads(from old: ChatPageFacts, to new: ChatPageFacts) -> Bool {
    old.chatId != new.chatId || old.answering != new.answering || old.temporary != new.temporary
      || (old.dictation != .idle && new.dictation == .idle)
  }

  /// A call for recording `id` is out.
  public func isBusy(_ id: String) -> Bool { calls.contains(id) }

  // MARK: Reading

  /// What a read came to.
  public enum Read: Equatable, Sendable {
    /// Its list was taken.
    case taken
    /// It failed for the draft still shown.
    case failed
    /// The page moved on, or a newer read or discard overtook it.
    case dropped
  }

  /// Reads the draft's recordings and whether Transcribe on Device can run.
  @discardableResult
  public func refresh() async -> Read {
    let accounts = accounts
    let chatId = current().chatId
    let temporary = temporary()
    reads += 1
    let read = reads
    let list = try? await client.call(Methods.RecordingsList.self, RecordingTarget(chatId: chatId, openChat: true))
    let status = try? await client.call(Methods.DictationStatus.self, DictationTarget())
    guard self.accounts == accounts, current().chatId == chatId, self.temporary() == temporary, reads == read
    else { return .dropped }
    if let status { localUnavailable = status.localUnavailable }
    guard let list else {
      onChange?()
      return .failed
    }
    take(list, accounts, chatId)
    return .taken
  }

  // MARK: Actions

  /// The recording as text: by the chat's backend (`server`) or the
  /// device's own recognizer (`local`). The words, for the same owner and
  /// chat only; nil when it failed (the core notes why, beside it) or the
  /// page moved on.
  public func transcribe(_ id: String, onDevice: Bool) async -> String? {
    guard transcribing == nil, let ready = claim(id) else { return nil }
    defer { release(id) }
    transcribing = id
    local = nil
    onChange?()
    defer {
      transcribing = nil
      onChange?()
    }
    let text = try? await client.call(
      Methods.RecordingsTranscribe.self,
      RecordingTranscribe(id: id, chatId: ready.chatId, engine: onDevice ? "local" : "server", openChat: true))
    guard still(ready) else { return nil }
    let seen = taken
    let read = await refresh()
    if text != nil, unchecked(read, since: seen, ready, id) { fail(.transcription, id) }
    // A send meanwhile discarded it with the draft: its words are not the
    // next draft's, as Flutter's row retires them. Only a list read since
    // can say it is still there.
    guard still(ready), taken > seen, listed(id), let words = text?.text.trimmingCharacters(in: .whitespacesAndNewlines),
      !words.isEmpty
    else { return nil }
    return words
  }

  /// The recording's audio (16 kHz WAV), for the share sheet, from the
  /// host's byte route. Nil when it failed (the line says so) or the page
  /// moved on.
  public func export(_ id: String) async -> FetchedBytes? {
    guard let ready = claim(id) else { return nil }
    defer { release(id) }
    var query = ["openChat": "1"]
    if let chatId = ready.chatId { query["chatId"] = chatId }
    do {
      let bytes = try await client.fetch(Routes.recording(id: id), query: query)
      guard still(ready) else { return nil }
      let seen = taken
      let read = await refresh()
      if unchecked(read, since: seen, ready, id) { fail(.export, id) }
      guard still(ready), taken > seen, listed(id) else { return nil }
      if let local, local.problem == .export, local.id == id {
        self.local = nil
        onChange?()
      }
      return bytes
    } catch {
      if still(ready) { fail(.export, id) }
      return nil
    }
  }

  /// Discards the recording, once the person confirmed it.
  public func discard(_ id: String) async {
    guard let ready = claim(id) else { return }
    defer { release(id) }
    do {
      let list = try await client.call(
        Methods.RecordingsDiscard.self, RecordingRef(id: id, chatId: ready.chatId, openChat: true))
      guard still(ready) else { return }
      if local?.id == id { local = nil }
      // Newer than any read still out: its older list is dropped.
      reads += 1
      take(list, ready.owner.accounts, ready.chatId)
    } catch {
      // Gone already (sent with the draft): nothing to say.
      if (error as? RpcError)?.code == .notFound {
        if still(ready) { await refresh() }
        return
      }
      if still(ready) { fail(.discard, id) }
    }
  }

  // MARK: Owner

  private typealias Ready = (owner: Owner, chatId: String?)

  private func claim(_ id: String) -> Ready? {
    guard calls.insert(id).inserted else { return nil }
    onChange?()
    return (owner, current().chatId)
  }

  private func release(_ id: String) {
    calls.remove(id)
    onChange?()
  }

  private func still(_ ready: Ready) -> Bool { ready.owner == owner && ready.chatId == current().chatId }

  private func listed(_ id: String) -> Bool { recordings.contains { $0.id == id } }

  /// A result whose checking read failed, for the page that asked while it
  /// still lists the recording: dropped, so the line says the action failed.
  private func unchecked(_ read: Read, since seen: Int, _ ready: Ready, _ id: String) -> Bool {
    read == .failed && taken == seen && still(ready) && listed(id)
  }

  private func fail(_ problem: Problem, _ id: String) {
    local = (problem, id, seenNoted, owner)
    onChange?()
  }

  private func take(_ list: RecordingList, _ accounts: Int, _ chatId: String?) {
    let sameDraft = held.map { $0.accounts == accounts && $0.chatId == chatId && $0.temporary == temporary() } ?? false
    held = (list, accounts, chatId, temporary())
    taken += 1
    seenNoted = max(sameDraft ? seenNoted : 0, list.recordings.compactMap(\.failureNoted).max() ?? 0)
    if let local, !list.recordings.contains(where: { $0.id == local.id }) { self.local = nil }
    onChange?()
  }

  private func accountChanged() {
    held = nil
    local = nil
    onChange?()
    Task { [weak self] in await self?.refresh() }
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session: what the last one said is read again (the core
      // tells no change of a draft's recordings itself).
      held = nil
      onChange?()
      Task { [weak self] in await self?.refresh() }
    default:
      break
    }
  }
}

/// Flutter's rule for a transcription's words: after what is in the field,
/// with a space between unless the field is empty or ends in one.
enum RecordingWords {
  static func appended(_ words: String, to field: String) -> String {
    guard !words.isEmpty else { return field }
    let separator = field.isEmpty || field.last?.isWhitespace == true ? "" : " "
    return field + separator + words
  }
}
