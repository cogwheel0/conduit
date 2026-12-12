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
    /// The core's: the capture was cut short, or it was not turned into text.
    case capture, transcription
    /// The page's own: Export or Discard failed here.
    case export, discard
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private var token: AnyObject?
  private var accounts = 0
  private var held: (list: RecordingList, owner: Owner, chatId: String?)?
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
  /// The largest `failureNoted` the lists of this owner's chat have shown:
  /// each draft's store counts its own, so another chat's says nothing.
  private var seenNoted = 0
  /// Why Transcribe on Device cannot run here, from `dictation.status`.
  public private(set) var localUnavailable: LocalTranscriptionUnavailable?
  /// Something shown changed.
  public var onChange: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    token = client.watch { [weak self] event in self?.take(event) }
  }

  private var owner: Owner { Owner(conversation: current().conversation, accounts: accounts) }

  /// The draft's recordings, oldest first; none until read for the chat
  /// shown, and none for a chat that keeps none (temporary, read-only).
  public var recordings: [RecordingDto] {
    guard let held, held.owner == owner, held.chatId == current().chatId, held.list.stored else { return [] }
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

  /// Reads the draft's recordings and whether Transcribe on Device can run.
  public func refresh() async {
    let owner = owner
    let chatId = current().chatId
    reads += 1
    let read = reads
    let list = try? await client.call(Methods.RecordingsList.self, RecordingTarget(chatId: chatId, openChat: true))
    let status = try? await client.call(Methods.DictationStatus.self, DictationTarget())
    guard self.owner == owner, current().chatId == chatId, reads == read else { return }
    if let status { localUnavailable = status.localUnavailable }
    if let list { take(list, owner, chatId) } else { onChange?() }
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
    await refresh()
    // A send meanwhile discarded it with the draft: its words are not the
    // next draft's, as Flutter's row retires them.
    guard still(ready), listed(id), let words = text?.text.trimmingCharacters(in: .whitespacesAndNewlines),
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
      await refresh()
      return still(ready) && listed(id) ? bytes : nil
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
      local = nil
      // Newer than any read still out: its older list is dropped.
      reads += 1
      take(list, ready.owner, ready.chatId)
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

  private func fail(_ problem: Problem, _ id: String) {
    local = (problem, id, seenNoted, owner)
    onChange?()
  }

  private func take(_ list: RecordingList, _ owner: Owner, _ chatId: String?) {
    let sameDraft = held.map { $0.owner == owner && $0.chatId == chatId } ?? false
    held = (list, owner, chatId)
    seenNoted = max(sameDraft ? seenNoted : 0, list.recordings.compactMap(\.failureNoted).max() ?? 0)
    if let local, !list.recordings.contains(where: { $0.id == local.id }) { self.local = nil }
    onChange?()
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // A new session: what the last one said is read again (the core
      // tells no change of a draft's recordings itself).
      held = nil
      onChange?()
      Task { [weak self] in await self?.refresh() }
    case .event(_, .success(.accountsChanged)):
      accounts += 1
      held = nil
      local = nil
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
