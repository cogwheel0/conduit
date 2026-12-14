import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The saved-recording line's state over the host: what is read for which
/// chat, the call each action sends, which failure shows, and the owner
/// rule.
@MainActor
final class ChatRecordingsModelTests: XCTestCase {
  private var host: FakeHost!
  private var model: ChatRecordingsModel!
  private var chatId: String? = "trip-notes"
  private var conversation = 1
  private var temporary = false

  override func setUp() async throws {
    host = FakeHost()
    chatId = "trip-notes"
    conversation = 1
    temporary = false
    model = ChatRecordingsModel(client: host) { [unowned self] in (self.chatId, self.conversation) } temporary: {
      [unowned self] in self.temporary
    }
    host.answer(Methods.DictationStatus.self, DictationStatus())
  }

  private func recording(_ id: String, _ failure: RecordingFailure? = nil, noted: Int? = nil) -> RecordingDto {
    RecordingDto(id: id, byteCount: 32_000, durationMs: 1_000, failure: failure, failureNoted: noted)
  }

  private func listing(_ recordings: RecordingDto...) {
    host.answer(Methods.RecordingsList.self, RecordingList(recordings: recordings))
  }

  func testItReadsTheOpenChatsDraftAndWhyOnDeviceCannotRun() async {
    listing(recording("red"))
    host.answer(Methods.DictationStatus.self, DictationStatus(localUnavailable: .needsNewerSystem))
    await model.refresh()
    XCTAssertEqual(model.recordings.map(\.id), ["red"])
    XCTAssertEqual(host.params(Methods.RecordingsList.self).last, RecordingTarget(chatId: "trip-notes", openChat: true))
    XCTAssertEqual(model.localUnavailable, .needsNewerSystem)

    // A new chat names none: the app knows its folder.
    chatId = nil
    host.answer(Methods.RecordingsList.self, RecordingList(stored: false))
    await model.refresh()
    XCTAssertEqual(host.params(Methods.RecordingsList.self).last, RecordingTarget(openChat: true))
    XCTAssertTrue(model.recordings.isEmpty)
  }

  func testTranscribeSendsTheEngineAskedForAndGivesTheWords() async {
    listing(recording("red"))
    await model.refresh()
    host.answer(Methods.RecordingsTranscribe.self, VoiceTranscript(text: " Words said here. "))

    let words = await model.transcribe("red", onDevice: true)
    XCTAssertEqual(words, "Words said here.")
    XCTAssertEqual(
      host.params(Methods.RecordingsTranscribe.self).last,
      RecordingTranscribe(id: "red", chatId: "trip-notes", engine: "local", openChat: true))

    _ = await model.transcribe("red", onDevice: false)
    XCTAssertEqual(host.params(Methods.RecordingsTranscribe.self).last?.engine, "server")
  }

  func testAFailedTranscriptionShowsTheReasonTheCoreNoted() async {
    listing(recording("red"))
    await model.refresh()
    host.fail(Methods.RecordingsTranscribe.self, .serverError)
    listing(recording("red", .transcription, noted: 2))

    let words = await model.transcribe("red", onDevice: false)
    XCTAssertNil(words)
    XCTAssertEqual(model.problem?.id, "red")
    XCTAssertEqual(model.problem?.problem, .transcription)
  }

  func testAReplyForAnotherConversationChangesNothingAndASecondPressSendsNothing() async throws {
    listing(recording("red"))
    await model.refresh()
    host.answer(Methods.RecordingsTranscribe.self, VoiceTranscript(text: "Words said here."))
    host.hold(Methods.RecordingsTranscribe.self)
    defer { host.unhold(Methods.RecordingsTranscribe.self) }
    let first = Task { await model.transcribe("red", onDevice: false) }
    let held = await host.untilHeld(Methods.RecordingsTranscribe.self)
    XCTAssertTrue(held)

    let second = await model.transcribe("red", onDevice: false)
    XCTAssertNil(second)
    XCTAssertEqual(host.count(Methods.RecordingsTranscribe.self), 1)
    XCTAssertNil(model.problem, "nothing shows while a transcription runs")

    conversation += 1
    host.release(Methods.RecordingsTranscribe.self)
    let words = await first.value
    XCTAssertNil(words, "the words never reach another conversation's field")
  }

  /// A send meanwhile discarded the draft's recordings (the app's
  /// `NativeSendRecordings`): the conversation and chat are the same, but a
  /// result for a recording no longer listed does nothing, as Flutter's row
  /// retires it.
  func testAResultForARecordingSentMeanwhileDoesNothing() async {
    listing(recording("red"))
    await model.refresh()
    host.answer(Methods.RecordingsTranscribe.self, VoiceTranscript(text: "Words said here."))
    host.hold(Methods.RecordingsTranscribe.self)
    defer { host.unhold(Methods.RecordingsTranscribe.self) }
    let transcribing = Task { await model.transcribe("red", onDevice: false) }
    let held = await host.untilHeld(Methods.RecordingsTranscribe.self)
    XCTAssertTrue(held)
    listing()
    host.release(Methods.RecordingsTranscribe.self)
    let words = await transcribing.value
    XCTAssertNil(words, "the words of a recording sent with the last message reach no field")

    listing(recording("blue"))
    await model.refresh()
    host.fetchAnswers["/recordings/blue"] = [.success(FetchedBytes(body: Data([1]), contentType: "audio/wav"))]
    listing()
    let bytes = await model.export("blue")
    XCTAssertNil(bytes, "no share sheet for a recording that is gone")
  }

  func testTheNewestFailureShowsAndThePagesOwnErrorUntilANewerOne() async {
    listing(
      recording("red", .capture, noted: 1), recording("blue", .transcription, noted: 3),
      recording("green", .transcription, noted: 2))
    await model.refresh()
    XCTAssertEqual(model.problem?.id, "blue")

    // Export fails here: the page's own error is the newest.
    let bytes = await model.export("red")
    XCTAssertNil(bytes)
    XCTAssertEqual(model.problem?.id, "red")
    XCTAssertEqual(model.problem?.problem, .export)

    // A failure noted after it shows instead.
    listing(
      recording("red", .capture, noted: 1), recording("blue", .transcription, noted: 3),
      recording("green", .transcription, noted: 4))
    await model.refresh()
    XCTAssertEqual(model.problem?.id, "green")
    XCTAssertEqual(model.problem?.problem, .transcription)
  }

  func testExportReadsTheOpenChatsRecordingFromTheByteRoute() async {
    listing(recording("red"))
    await model.refresh()
    host.fetchAnswers["/recordings/red"] = [.success(FetchedBytes(body: Data([1, 2]), contentType: "audio/wav"))]

    let bytes = await model.export("red")
    XCTAssertEqual(bytes?.body, Data([1, 2]))
    XCTAssertEqual(host.fetches.last?.path, "/recordings/red")
    XCTAssertEqual(host.fetches.last?.query, ["openChat": "1", "chatId": "trip-notes"])

    chatId = nil
    _ = await model.export("red")
    XCTAssertEqual(host.fetches.last?.query, ["openChat": "1"])
  }

  func testDiscardSendsTheRecordingAndSaysWhenItFails() async {
    listing(recording("red"), recording("blue"))
    await model.refresh()
    host.answer(Methods.RecordingsDiscard.self, RecordingList(recordings: [recording("blue")]))

    await model.discard("red")
    XCTAssertEqual(
      host.params(Methods.RecordingsDiscard.self).last, RecordingRef(id: "red", chatId: "trip-notes", openChat: true))
    XCTAssertEqual(model.recordings.map(\.id), ["blue"])

    host.fail(Methods.RecordingsDiscard.self, .serverError)
    await model.discard("blue")
    XCTAssertEqual(model.problem?.id, "blue")
    XCTAssertEqual(model.problem?.problem, .discard)

    // Gone already, sent with the draft: nothing to say.
    host.fail(Methods.RecordingsDiscard.self, .notFound)
    listing()
    await model.discard("blue")
    XCTAssertNil(model.problem)
  }

  func testAnotherAccountForgetsWhatWasRead() async {
    listing(recording("red"))
    await model.refresh()
    listing()
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    XCTAssertTrue(model.recordings.isEmpty)
  }

  func testANewSessionReadsTheRecordingsAgain() async {
    listing(recording("red"))
    await model.refresh()
    listing(recording("blue"))
    host.hold(Methods.RecordingsList.self)
    defer { host.unhold(Methods.RecordingsList.self) }
    host.emit(.connected(Self.handshake))
    XCTAssertTrue(model.recordings.isEmpty, "what the last session said is not shown")
    let asked = await host.untilHeld(Methods.RecordingsList.self)
    XCTAssertTrue(asked, "the new session reads them again")
    host.release(Methods.RecordingsList.self)
  }

  private static let handshake = HandshakeResponse(
    protocolVersion: protocolVersion,
    daemonVersion: "0.0.0",
    sessionId: "s",
    capabilities: Capabilities(),
    paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""),
    platform: "ios")

  /// What re-reads the draft's recordings when the app's facts change: the
  /// chat, an answer starting or ending (a send discards them), a dictation
  /// ending, temporary on or off. Typing does not.
  func testTheFactsThatReadTheRecordingsAgain() {
    let base = ChatPageFacts()
    func rereads(_ change: (inout ChatPageFacts) -> Void) -> Bool {
      var next = base
      change(&next)
      return ChatRecordingsModel.rereads(from: base, to: next)
    }
    XCTAssertTrue(rereads { $0.chatId = "trip-notes" })
    XCTAssertTrue(rereads { $0.answering = true })
    XCTAssertTrue(rereads { $0.temporary = true }, "a temporary chat keeps none")
    XCTAssertFalse(rereads { $0.draft = "Pack the blue tent" })
    XCTAssertFalse(rereads { $0.languageTag = "de" })
    var listening = base
    listening.dictation = .listening
    XCTAssertTrue(ChatRecordingsModel.rereads(from: listening, to: base), "a dictation ended")
    XCTAssertFalse(ChatRecordingsModel.rereads(from: base, to: listening))
    var temporary = base
    temporary.temporary = true
    XCTAssertTrue(ChatRecordingsModel.rereads(from: temporary, to: base), "temporary off")
  }

  /// A discard answered while a read is out: the read's older list does not
  /// bring the recording back.
  func testAReadOvertakenByADiscardDoesNotBringItBack() async {
    listing(recording("red"), recording("blue"))
    await model.refresh()
    host.hold(Methods.DictationStatus.self)
    defer { host.unhold(Methods.DictationStatus.self) }
    let reading = Task { await model.refresh() }
    let held = await host.untilHeld(Methods.DictationStatus.self)
    XCTAssertTrue(held)
    host.answer(Methods.RecordingsDiscard.self, RecordingList(recordings: [recording("blue")]))
    await model.discard("red")
    host.release(Methods.DictationStatus.self)
    await reading.value
    XCTAssertEqual(model.recordings.map(\.id), ["blue"])
  }

  /// Each draft's store counts its own failures: what another chat's store
  /// counted says nothing of this one's order.
  func testOneChatsFailureCountsDoNotOrderAnothers() async {
    listing(recording("red", .transcription, noted: 50))
    await model.refresh()

    chatId = "garden-notes"
    conversation += 1
    listing(recording("blue", .transcription, noted: 3))
    await model.refresh()
    _ = await model.export("blue")
    XCTAssertEqual(model.problem?.problem, .export)
    listing(recording("blue", .transcription, noted: 4))
    await model.refresh()
    XCTAssertEqual(model.problem?.problem, .transcription, "a failure noted after the Export error shows")
  }

  /// The page opens straight on a chat: the facts name it while the
  /// transcript is still on conversation 0, and opening it moves the
  /// transcript to 1. The draft is the chat's either way: the read counts,
  /// and so does one taken before the move.
  func testOpeningTheChatUnderAReadKeepsItsRecordings() async {
    listing(recording("red"))
    host.hold(Methods.RecordingsList.self)
    defer { host.unhold(Methods.RecordingsList.self) }
    let reading = Task { await model.refresh() }
    let held = await host.untilHeld(Methods.RecordingsList.self)
    XCTAssertTrue(held)
    conversation += 1
    host.release(Methods.RecordingsList.self)
    await reading.value
    XCTAssertEqual(model.recordings.map(\.id), ["red"], "a read answered after the chat opened")

    conversation += 1
    XCTAssertEqual(model.recordings.map(\.id), ["red"], "a read taken before it")
  }

  /// A result counts only against a list read after it arrived: a read that
  /// fails says nothing of whether its recording is still there, so the
  /// result is dropped and the line says the action failed.
  func testAResultWithNoFreshListShowsTheActionFailed() async {
    listing(recording("red"))
    await model.refresh()
    host.fetchAnswers["/recordings/red"] = [.success(FetchedBytes(body: Data([1]), contentType: "audio/wav"))]
    host.fail(Methods.RecordingsList.self, .serverError)
    let bytes = await model.export("red")
    XCTAssertNil(bytes)
    XCTAssertEqual(model.problem?.id, "red")
    XCTAssertEqual(model.problem?.problem, .export)

    host.answer(Methods.RecordingsTranscribe.self, VoiceTranscript(text: "Words said here."))
    let words = await model.transcribe("red", onDevice: false)
    XCTAssertNil(words)
    XCTAssertEqual(model.problem?.id, "red")
    XCTAssertEqual(model.problem?.problem, .transcription)

    // For a conversation the page left, nothing.
    listing(recording("blue"))
    await model.refresh()
    host.fetchAnswers["/recordings/blue"] = [.success(FetchedBytes(body: Data([1]), contentType: "audio/wav"))]
    host.fail(Methods.RecordingsList.self, .serverError)
    host.hold(Methods.RecordingsList.self)
    defer { host.unhold(Methods.RecordingsList.self) }
    let exporting = Task { await model.export("blue") }
    let checking = await host.untilHeld(Methods.RecordingsList.self)
    XCTAssertTrue(checking)
    conversation += 1
    host.release(Methods.RecordingsList.self)
    let other = await exporting.value
    XCTAssertNil(other)
    XCTAssertNil(model.problem)
  }

  /// Discarding one recording leaves another's newer error showing.
  func testADiscardKeepsAnotherRecordingsError() async {
    listing(recording("red"), recording("blue"))
    await model.refresh()
    host.answer(Methods.RecordingsDiscard.self, RecordingList(recordings: [recording("blue")]))
    host.hold(Methods.RecordingsDiscard.self)
    defer { host.unhold(Methods.RecordingsDiscard.self) }
    let discarding = Task { await model.discard("red") }
    let held = await host.untilHeld(Methods.RecordingsDiscard.self)
    XCTAssertTrue(held)
    _ = await model.export("blue")
    XCTAssertEqual(model.problem?.problem, .export)
    host.release(Methods.RecordingsDiscard.self)
    await discarding.value
    XCTAssertEqual(model.recordings.map(\.id), ["blue"])
    XCTAssertEqual(model.problem?.id, "blue")
    XCTAssertEqual(model.problem?.problem, .export)
  }

  func testAnExportThatWorksClearsItsEarlierError() async {
    listing(recording("red"))
    await model.refresh()
    _ = await model.export("red")
    XCTAssertEqual(model.problem?.problem, .export)
    host.fetchAnswers["/recordings/red"] = [.success(FetchedBytes(body: Data([1]), contentType: "audio/wav"))]
    let bytes = await model.export("red")
    XCTAssertNotNil(bytes)
    XCTAssertNil(model.problem)
  }

  /// A temporary chat keeps no recordings: the model lists none for it
  /// before any read says so, and a result for one does nothing even when
  /// the read after it fails.
  func testATemporaryChatHoldsNone() async {
    listing(recording("red"))
    await model.refresh()
    host.answer(Methods.RecordingsTranscribe.self, VoiceTranscript(text: "Words said here."))
    host.hold(Methods.RecordingsTranscribe.self)
    defer { host.unhold(Methods.RecordingsTranscribe.self) }
    let transcribing = Task { await model.transcribe("red", onDevice: false) }
    let held = await host.untilHeld(Methods.RecordingsTranscribe.self)
    XCTAssertTrue(held)
    temporary = true
    XCTAssertTrue(model.recordings.isEmpty, "none listed for a temporary chat")
    host.fail(Methods.RecordingsList.self, .serverError)
    host.release(Methods.RecordingsTranscribe.self)
    let words = await transcribing.value
    XCTAssertNil(words)
  }

  func testWordsJoinTheFieldAsFlutterJoinsThem() {
    XCTAssertEqual(RecordingWords.appended("Hello.", to: ""), "Hello.")
    XCTAssertEqual(RecordingWords.appended("Hello.", to: "Notes:"), "Notes: Hello.")
    XCTAssertEqual(RecordingWords.appended("Hello.", to: "Notes: "), "Notes: Hello.")
  }
}
