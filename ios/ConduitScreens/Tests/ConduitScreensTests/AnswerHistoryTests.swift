import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// An answer bar's Retry Without Reasoning Effort, Fork, Branch from Here
/// and Undo Last Turn: offered as the core offered them, what each sends,
/// and what a reply does once the page moved on. The host is a fake; every
/// chat is invented.
@MainActor
final class AnswerHistoryTests: XCTestCase {
  private let host = FakeHost()

  private static let question = TranscriptModelTests.question("q1", "Which ferry leaves first?")

  /// An answer as the core sends it, with the bar it offered (`answer`).
  private static func answer(_ id: String = "a1", offered: [String], effortRefused: Bool = false) -> ChatMessageDto {
    var answer = TranscriptModelTests.answer(id, "The 7:40 to the island.")
    answer.answer = AnswerPresentationDto(
      canRegenerate: true, footerActions: offered.map { AnswerFooterActionDto(id: $0, enabled: true, showsStop: false) })
    answer.retryWithoutEffort = effortRefused
    return answer
  }

  /// The page once its first read of the chat is in (`fetched`).
  private func shown(
    _ messages: [ChatMessageDto], readOnly: Bool = false, hasOlder: Bool = false
  ) async -> TranscriptModel {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(
      Methods.ChatsGet.self,
      ChatResult(
        chat: ChatDetail(
          summary: ChatSummary(id: "c1", title: "Ferries", updatedAtMs: 0), messages: messages, readOnly: readOnly,
          hasOlder: hasOlder)))
    let model = TranscriptModel(client: host) { _ in }
    await withCheckedContinuation { (read: CheckedContinuation<Void, Never>) in
      var waiting: CheckedContinuation<Void, Never>? = read
      model.onMilestone = { milestone in
        guard case .fetched = milestone else { return }
        waiting?.resume()
        waiting = nil
      }
      Task { await model.start() }
    }
    model.onMilestone = nil
    return model
  }

  private func actions(_ row: TranscriptRow) -> [AnswerAction] { (row.bar.inline + row.bar.more).map(\.action) }

  // MARK: Offered

  func testTheBarOffersWhatTheCoreOfferedInTheRulesOrder() async {
    let model = await shown([
      Self.question, Self.answer(offered: ["copy", "regenerate", "fork", "hermes-branch", "hermes-undo", "share"]),
    ])
    XCTAssertEqual(model.rows[1].bar.inline.map(\.action), [.copy, .tts, .regenerate])
    XCTAssertEqual(
      model.rows[1].bar.more.map(\.action), [.fork, .hermesBranch, .hermesUndo, .share, .delete],
      "in More, in the rule's order: the Hermes history is never inline in the automatic layout")

    let plain = await shown([Self.question, Self.answer(offered: ["copy", "regenerate", "share"])])
    XCTAssertEqual(actions(plain.rows[1]), [.copy, .tts, .regenerate, .share, .delete], "the core offered none of them")
  }

  func testNoneWhileTheChatAnswers() async {
    let later = TranscriptModelTests.answer("a2", "And the 8:10.", streaming: true)
    let model = await shown([
      Self.question, Self.answer(offered: ["fork", "hermes-branch", "hermes-undo"]),
      TranscriptModelTests.question("q2", "And after that?"), later,
    ])
    XCTAssertTrue(model.answering)
    let bar = actions(model.rows[1])
    XCTAssertTrue(bar.contains(.copy), "\(bar)")
    XCTAssertFalse(bar.contains(.fork), "\(bar)")
    XCTAssertFalse(bar.contains(.hermesBranch), "\(bar)")
    XCTAssertFalse(bar.contains(.hermesUndo), "\(bar)")
  }

  func testRetryWithoutReasoningEffortFollowsTheCoresReadingOfTheError() async {
    var failed = Self.answer(offered: [], effortRefused: true)
    failed.blocks = [MessageBlockDto(kind: .error, error: "reasoning_effort is not supported")]
    let model = await shown([Self.question, failed])
    XCTAssertEqual(Array(actions(model.rows[1]).prefix(4)), [.copy, .tts, .retry, .retryWithoutEffort])

    failed.retryWithoutEffort = false
    let other = await shown([Self.question, failed])
    XCTAssertFalse(actions(other.rows[1]).contains(.retryWithoutEffort), "another error")
  }

  /// A read-only chat regenerates nothing: as the core's own bar for it
  /// (`regenerateAvailable` false), no Retry Without Reasoning Effort.
  func testAReadOnlyChatOffersNoRetryWithoutReasoningEffort() async {
    var failed = Self.answer(offered: [], effortRefused: true)
    failed.blocks = [MessageBlockDto(kind: .error, error: "reasoning_effort is not supported")]
    let model = await shown([Self.question, failed], readOnly: true)
    XCTAssertTrue(model.readOnly)
    XCTAssertFalse(actions(model.rows[1]).contains(.retryWithoutEffort), "\(actions(model.rows[1]))")
  }

  /// The core reads the effort refusal for the message only, not for each
  /// version: an earlier version shown offers no Retry Without Reasoning
  /// Effort, whatever the message's own error was.
  func testAnEarlierVersionShownOffersNoRetryWithoutReasoningEffort() async {
    var failed = Self.answer(offered: [], effortRefused: true)
    failed.blocks = [MessageBlockDto(kind: .error, error: "reasoning_effort is not supported")]
    failed.versions = [
      ChatMessageVersionDto(
        id: "a0", content: "", timestampMs: 0,
        blocks: [MessageBlockDto(kind: .error, error: "The server is busy.")], errorCode: "serverError")
    ]
    let model = await shown([Self.question, failed])
    XCTAssertTrue(actions(model.rows[1]).contains(.retryWithoutEffort), "the message itself")
    model.showVersion(of: "a1", step: -1)
    XCTAssertEqual(model.rows[1].version, 0)
    XCTAssertTrue(actions(model.rows[1]).contains(.retry), "\(actions(model.rows[1]))")
    XCTAssertFalse(actions(model.rows[1]).contains(.retryWithoutEffort), "another version's error")
  }

  func testAVersionShownForksFromItOnlyWhereTheServerKeepsIt() {
    var answer = Self.answer(offered: ["fork"])
    answer.versions = [
      ChatMessageVersionDto(id: "a0", content: "The 8:10.", timestampMs: 0),
      ChatMessageVersionDto(id: "a1-old", content: "The 9:00.", timestampMs: 0),
    ]
    answer.siblingIds = ["a0", "a1"]
    XCTAssertEqual(TranscriptModel.forkTarget(answer, version: nil), "a1")
    XCTAssertEqual(TranscriptModel.forkTarget(answer, version: 0), "a0")
    XCTAssertNil(TranscriptModel.forkTarget(answer, version: 1), "not an alternative the server keeps")
    XCTAssertNil(TranscriptModel.forkTarget(answer, version: 5))

    var facts = FooterFacts()
    TranscriptModel.offerHistory(&facts, answer, version: 1, idle: true)
    XCTAssertFalse(facts.canFork)
    TranscriptModel.offerHistory(&facts, answer, version: 0, idle: true)
    XCTAssertTrue(facts.canFork)
  }

  // MARK: Sent

  func testRetryWithoutReasoningEffortRegeneratesWithoutIt() async throws {
    let model = await shown([Self.question, Self.answer(offered: [])])
    host.answer(Methods.TurnsRegenerate.self, SendTurnAccepted(chatId: "c1", userMessageId: "q1", assistantMessageId: "a2"))
    try await model.regenerate("a1", withoutReasoningEffort: true)
    XCTAssertEqual(
      host.params(Methods.TurnsRegenerate.self),
      [RegenerateTurn(chatId: "c1", messageId: "a1", withoutReasoningEffort: true)])
  }

  /// An answer with a report of the server's in it, over two pages: the older
  /// page holds the start of its last part and sends the held rows again, as
  /// they were when that page was read.
  func testAnAnswerIsWrittenAgainFromWhereTheCoreSays() async throws {
    var failed = TranscriptModelTests.answer("a5", "")
    (failed.errorCode, failed.regenerateFrom) = ("generic", "a4")
    let model = await shown(
      [TranscriptModelTests.answer("a4", "Read again since."), failed], hasOlder: true)
    host.answer(
      Methods.TurnsRegenerate.self, SendTurnAccepted(chatId: "c1", userMessageId: "s1", assistantMessageId: "a6"))
    try await model.regenerate("a5")

    var report = TranscriptModelTests.question("s1", "Two ferries found.")
    report.serverWritten = .subagent
    var fourth = TranscriptModelTests.answer("a4", "An older state.")
    var fifth = TranscriptModelTests.answer("a5", "An older state.")
    (fourth.regenerateFrom, fifth.regenerateFrom) = ("a3", "a3")
    var second = TranscriptModelTests.answer("a2", "Still looking.")
    second.regenerateFrom = "a1"
    host.answer(
      Methods.ChatsLoadOlder.self,
      ChatOlderResult(
        messages: [
          Self.question, TranscriptModelTests.answer("a1", "I asked a helper."), second, report,
          TranscriptModelTests.answer("a3", "Two of them."), fourth, fifth,
        ], hasOlder: false))
    try await model.loadOlder()
    XCTAssertEqual(model.rows.filter { $0.kind == .answer }.map(\.id), ["a1", "a2", "a3", "a4", "a5"])
    XCTAssertEqual(model.stored.suffix(2).map(\.content), ["Read again since.", ""], "the newer state stays")
    XCTAssertEqual(model.stored.last?.errorCode, "generic")

    for row in ["a5", "a3", "a2"] { try await model.regenerate(row) }
    XCTAssertEqual(host.params(Methods.TurnsRegenerate.self).map(\.messageId), ["a4", "a3", "a3", "a1"])
  }

  func testEachActionSendsItsCall() async {
    let actions = AnswerHistoryActions(client: host) { ("c1", 1) }
    host.answer(Methods.ChatsFork.self, ChatForked(chatId: "c9"))
    host.answer(Methods.HermesHistoryBranch.self, HermesSessionDto(id: "s9", chatId: "local:hermes_s9", title: ""))
    host.answer(Methods.HermesHistoryUndo.self, OkResult(ok: true), OkResult(ok: false))

    let forked = await actions.fork("a1", of: "c1", openWebUi: true)
    let branched = await actions.branch("a1", of: "c1")
    let undone = await actions.undo("c1")
    let again = await actions.undo("c1")

    XCTAssertEqual(host.params(Methods.ChatsFork.self), [ForkChat(chatId: "c1", messageId: "a1")])
    XCTAssertEqual(host.params(Methods.HermesHistoryBranch.self), [HermesBranch(chatId: "c1", messageId: "a1")])
    XCTAssertEqual(host.params(Methods.HermesHistoryUndo.self), [ChatRef(id: "c1"), ChatRef(id: "c1")])
    XCTAssertEqual(forked, .openChat("c9"))
    XCTAssertEqual(branched, .openSession("s9"))
    XCTAssertEqual(undone, .undone)
    XCTAssertEqual(again, .nothingUndone)
  }

  /// The phone's host opens the fork where its chat was open: the page is
  /// on it by the reply, and only says so.
  func testAForkTheAppOpenedIsOnlySaid() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = AnswerHistoryActions(client: host) { shown }
    host.answer(Methods.ChatsFork.self, ChatForked(chatId: "c9"))
    host.hold(Methods.ChatsFork.self)
    let forking = Task { await actions.fork("a1", of: "c1", openWebUi: true) }
    _ = await host.untilHeld(Methods.ChatsFork.self)
    host.unhold(Methods.ChatsFork.self)
    shown = ("c9", 2)
    host.release(Methods.ChatsFork.self)
    let outcome = await forking.value
    XCTAssertEqual(outcome, .forkOpened)
  }

  func testWhatACallMadeDoesNotOpenOnceThePageShowsAnotherChat() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = AnswerHistoryActions(client: host) { shown }
    host.answer(Methods.ChatsFork.self, ChatForked(chatId: "c9"))
    host.answer(Methods.HermesHistoryBranch.self, HermesSessionDto(id: "s9", chatId: "local:hermes_s9", title: ""))
    for method in ["fork", "branch"] {
      shown = ("c1", 1)
      if method == "fork" { host.hold(Methods.ChatsFork.self) } else { host.hold(Methods.HermesHistoryBranch.self) }
      let running = Task {
        method == "fork" ? await actions.fork("a1", of: "c1", openWebUi: true) : await actions.branch("a1", of: "c1")
      }
      if method == "fork" {
        _ = await host.untilHeld(Methods.ChatsFork.self)
        host.unhold(Methods.ChatsFork.self)
      } else {
        _ = await host.untilHeld(Methods.HermesHistoryBranch.self)
        host.unhold(Methods.HermesHistoryBranch.self)
      }
      shown = ("c2", 2)
      if method == "fork" { host.release(Methods.ChatsFork.self) } else { host.release(Methods.HermesHistoryBranch.self) }
      let outcome = await running.value
      XCTAssertEqual(outcome, .ignored, method)
    }
  }

  func testAPickForAChatThePageNoLongerShowsSendsNothing() async {
    let actions = AnswerHistoryActions(client: host) { ("c2", 2) }
    let forked = await actions.fork("a1", of: "c1", openWebUi: true)
    let undone = await actions.undo("c1")
    XCTAssertEqual(forked, .ignored)
    XCTAssertEqual(undone, .ignored)
    XCTAssertEqual(host.count(Methods.ChatsFork.self), 0)
    XCTAssertEqual(host.count(Methods.HermesHistoryUndo.self), 0)
  }

  func testASecondPickWhileOneIsOutSendsNothing() async {
    let actions = AnswerHistoryActions(client: host) { ("c1", 1) }
    host.answer(Methods.HermesHistoryUndo.self, OkResult(ok: true))
    host.hold(Methods.HermesHistoryUndo.self)
    let first = Task { await actions.undo("c1") }
    _ = await host.untilHeld(Methods.HermesHistoryUndo.self)
    // Only the first is held: a call that should not go out is answered, and fails the test.
    host.unhold(Methods.HermesHistoryUndo.self)
    XCTAssertTrue(actions.acting)
    let again = await actions.undo("c1")
    let branch = await actions.branch("a1", of: "c1")
    XCTAssertEqual(again, .ignored)
    XCTAssertEqual(branch, .ignored)
    host.release(Methods.HermesHistoryUndo.self)
    let outcome = await first.value
    XCTAssertEqual(outcome, .undone)
    XCTAssertEqual(host.count(Methods.HermesHistoryUndo.self), 1)
    XCTAssertEqual(host.count(Methods.HermesHistoryBranch.self), 0)
    XCTAssertFalse(actions.acting)
  }

  /// As Flutter's page says it from wherever the person went: a refusal
  /// of the same account is said after the chat changed.
  func testARefusalIsSaidForTheSameAccountAfterTheChatChanged() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = AnswerHistoryActions(client: host) { shown }
    host.fail(Methods.HermesHistoryUndo.self, .internal)
    host.hold(Methods.HermesHistoryUndo.self)
    let undoing = Task { await actions.undo("c1") }
    _ = await host.untilHeld(Methods.HermesHistoryUndo.self)
    host.unhold(Methods.HermesHistoryUndo.self)
    shown = ("c2", 2)
    host.release(Methods.HermesHistoryUndo.self)
    let outcome = await undoing.value
    XCTAssertEqual(outcome, .failed(.undo))
  }

  func testNothingOfItReachesAnotherAccount() async {
    let actions = AnswerHistoryActions(client: host) { ("c1", 1) }
    host.answer(Methods.HermesHistoryUndo.self, OkResult(ok: true))
    host.hold(Methods.HermesHistoryUndo.self)
    let undoing = Task { await actions.undo("c1") }
    _ = await host.untilHeld(Methods.HermesHistoryUndo.self)
    host.unhold(Methods.HermesHistoryUndo.self)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    host.release(Methods.HermesHistoryUndo.self)
    let undone = await undoing.value
    XCTAssertEqual(undone, .ignored)

    host.fail(Methods.ChatsFork.self, .sessionExpired)
    let forked = await actions.fork("a1", of: "c1", openWebUi: true)
    XCTAssertEqual(forked, .ignored, "signed out meanwhile")
  }

  func testAForkRefusalTakesFlutterWordsForTheCoresReason() async {
    let strings = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let actions = AnswerHistoryActions(client: host) { ("c1", 1) }
    func refused(_ reason: String?, openWebUi: Bool = true) async -> String? {
      host.answers[Methods.ChatsFork.name] = [
        .failure(RpcError(code: .conflict, args: reason.map { ["reason": $0] } ?? [:]))
      ]
      return AnswerHistoryActions.words(await actions.fork("a1", of: "c1", openWebUi: openWebUi), strings: strings)
    }
    let words = await refused("responseRunning")
    XCTAssertEqual(words, strings.chatBranchWaitForResponse)
    let offline = await refused("offline")
    XCTAssertEqual(offline, strings.chatForkOffline)
    let forbidden = await refused("forkForbidden")
    XCTAssertEqual(forbidden, strings.chatForkForbidden)
    let unknown = await refused(nil)
    XCTAssertEqual(unknown, strings.chatForkFailed)
    let libreChat = await refused(nil, openWebUi: false)
    XCTAssertEqual(libreChat, strings.libreChatCopyFailed, "LibreChat's copy")
  }

  func testACallRefusedByAlwaysSaysSo() async {
    let strings = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let actions = AnswerHistoryActions(client: host) { ("c1", 1) }
    host.refuse(Methods.ChatsFork.self)
    host.refuse(Methods.HermesHistoryBranch.self)
    host.refuse(Methods.HermesHistoryUndo.self, reason: "notInBuild")
    let outcomes = [
      await actions.fork("a1", of: "c1", openWebUi: true), await actions.branch("a1", of: "c1"),
      await actions.undo("c1"),
    ]
    XCTAssertEqual(
      outcomes, [.failed(.refused(.notConnected)), .failed(.refused(.notConnected)), .failed(.refused(.notInBuild))])
    XCTAssertEqual(
      outcomes.map { AnswerHistoryActions.words($0, strings: strings) },
      [strings.tailscaleAlwaysNotConnected, strings.tailscaleAlwaysNotConnected, strings.tailscaleAlwaysNotInBuild])
  }
}
