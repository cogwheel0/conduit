import ConduitProtocol
import XCTest

@testable import ConduitScreens

private func session(
  _ id: String,
  pinned: Bool = false,
  archived: Bool = false,
  running: Bool = false
) -> HermesSessionDto {
  HermesSessionDto(
    id: id, chatId: "local:hermes_\(id)", title: "Tide notes \(id)", listTitle: "Tide notes \(id)",
    pinned: pinned, archived: archived, running: running)
}

@MainActor
final class HermesSessionsModelTests: XCTestCase {
  private var host: FakeHost!
  private var clock: FakeClock!
  private var handedOff: [DrawerHandOff] = []

  override func setUp() async throws {
    host = FakeHost()
    clock = FakeClock()
    handedOff = []
    // A server without jobs, unless a test offers them: no Scheduled Agents.
    host.answer(Methods.HermesStatus.self, status(jobs: false))
    // And without bots, unless a test gives some.
    host.answer(Methods.HermesBotsList.self, HermesBots())
  }

  private func status(jobs: Bool, connection: String? = "first") -> HermesStatus {
    HermesStatus(
      configured: true, reachable: true, capabilities: HermesCapabilitiesDto(jobs: jobs),
      connection: connection)
  }

  private func job(_ id: String, enabled: Bool = true) -> HermesJobDto {
    HermesJobDto(id: id, name: "Tide report \(id)", enabled: enabled)
  }

  private func summary(_ model: HermesSessionsModel) -> HermesSchedulesSummary? {
    guard case .scheduledAgents(let summary)? = model.row("scheduledAgents") else { return nil }
    return summary
  }

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func made(shownChat: String? = nil) -> HermesSessionsModel {
    let model = HermesSessionsModel(
      client: host, shownChatId: shownChat, wait: { [clock] in await clock!.wait($0) })
    model.handOff = { [weak self] request in
      self?.handedOff.append(request)
      return .committed
    }
    return model
  }

  private func opened(_ first: HermesSessions, shownChat: String? = nil) async -> HermesSessionsModel {
    host.answer(Methods.HermesSessions.self, first)
    let model = made(shownChat: shownChat)
    model.activate()
    await settle()
    return model
  }

  private func ids(_ model: HermesSessionsModel) -> [String] {
    model.sections.flatMap(\.rows).map(\.id)
  }

  private func line(_ model: HermesSessionsModel, _ id: String) -> HermesSessionLine? {
    guard case .session(let line)? = model.row(id) else { return nil }
    return line
  }

  // MARK: Sections and states

  func testListsPinnedThenConversationsThenHiddenRunsThenArchivedClosed() async {
    let model = await opened(
      HermesSessions(
        sessions: [session("p", pinned: true), session("a"), session("b")],
        archived: [session("z", archived: true)], hiddenScheduledRuns: 2))

    XCTAssertEqual(
      ids(model),
      [
        "header:pinned", "session:p", "header:conversations", "session:a", "session:b",
        "hiddenRuns", "header:archived",
      ])
    XCTAssertEqual(model.row("header:pinned"), .header(.pinned, count: 1, open: nil))
    XCTAssertEqual(model.row("header:conversations"), .header(.conversations, count: 2, open: nil))
    XCTAssertEqual(model.row("header:archived"), .header(.archived, count: 1, open: false))
    XCTAssertEqual(model.row("hiddenRuns"), .hiddenRuns(count: 2))
    XCTAssertEqual(line(model, "session:p")?.showsPin, true, "pinned rows show the pin in Pinned too")

    model.toggleArchived()
    XCTAssertEqual(ids(model).suffix(2), ["header:archived", "session:z"])
    XCTAssertEqual(model.row("header:archived"), .header(.archived, count: 1, open: true))
  }

  func testNothingIsAskedUntilTheHermesHistoryShows() async {
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    let model = made()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 0)
    XCTAssertEqual(model.content, .loading)

    model.activate()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 1)
    model.activate()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 1, "shown again, it is not asked again")
    XCTAssertEqual(model.content, .rows)
  }

  /// Two reads can each list a session that moved between them (archived
  /// meanwhile, or across a page): it is one row, as the newer read has it.
  func testASessionListedTwiceIsOneRow() async {
    let model = await opened(
      HermesSessions(
        sessions: [session("a"), session("b"), session("a")],
        archived: [session("b", archived: true), session("z", archived: true), session("z", archived: true)]))
    model.toggleArchived()

    XCTAssertEqual(
      ids(model), ["header:conversations", "session:a", "header:archived", "session:b", "session:z"])
    XCTAssertEqual(model.row("header:conversations"), .header(.conversations, count: 1, open: nil))
    XCTAssertEqual(model.row("header:archived"), .header(.archived, count: 2, open: true))

    // A hit for it is drawn from the same copy.
    host.answer(
      Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("b")], offered: true))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(line(model, "hit:b")?.actions, [.unarchive, .hide, .fork, .rename, .delete])
  }

  func testAFailedListSaysSoAndRetryAsksAgain() async {
    host.fail(Methods.HermesSessions.self, .daemonUnavailable)
    let model = made()
    model.activate()
    await settle()
    XCTAssertEqual(model.content, .failed(.daemonUnavailable))

    // A search shows its own rows over the failure, which is back once the
    // search is cleared.
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(hits: [hit("a")], titlesOnly: .unreachable))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.content, .rows)
    XCTAssertEqual(ids(model), ["titlesOnly", "hit:a"])
    // A pull that fails says so over the search's rows.
    await model.refresh()
    XCTAssertEqual(model.failure, .refresh)
    model.failure = nil
    XCTAssertEqual(ids(model), ["titlesOnly", "hit:a"])
    model.search("")
    XCTAssertEqual(model.content, .failed(.daemonUnavailable))

    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    model.retry()
    await settle()
    XCTAssertEqual(model.content, .rows)
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
  }

  func testNoSessionsIsEmptyButHiddenRunsOrAFailedArchiveIsNot() async {
    let model = await opened(HermesSessions())
    XCTAssertEqual(ids(model), ["empty"])

    host.answer(Methods.HermesSessions.self, HermesSessions(hiddenScheduledRuns: 3))
    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    await settle()
    XCTAssertEqual(ids(model), ["hiddenRuns"])

    host.answer(Methods.HermesSessions.self, HermesSessions(archivedFailed: true))
    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    await settle()
    XCTAssertEqual(ids(model), ["header:archived", "archivedFailed"])
    XCTAssertEqual(model.row("header:archived"), .header(.archived, count: nil, open: nil))

    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    model.retryArchived()
    await settle()
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
  }

  func testOnlyTheNewestListShowsAndChangesTogetherCostOneMore() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.hold(Methods.HermesSessions.self)
    host.answer(
      Methods.HermesSessions.self, HermesSessions(sessions: [session("b")]),
      HermesSessions(sessions: [session("c")]))

    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    await settle()
    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 2, "one on its way, no more yet")
    host.release(Methods.HermesSessions.self)
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 3, "one more for the changes after it")
    host.release(Methods.HermesSessions.self)
    await model.settled()
    XCTAssertEqual(ids(model), ["header:conversations", "session:c"])
  }

  func testShowScheduledRunsTurnsTheSettingOnAndListsAgain() async {
    let model = await opened(HermesSessions(sessions: [session("a")], hiddenScheduledRuns: 1))
    host.answer(Methods.SettingsSet.self, AppSettingsDto())
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a"), session("run")]))

    await model.showScheduledRuns()

    XCTAssertEqual(host.params(Methods.SettingsSet.self).map(\.hermesShowScheduledSessions), [true])
    XCTAssertEqual(ids(model), ["header:conversations", "session:a", "session:run"])
  }

  // MARK: Rows and hand-offs

  func testTheSessionFlutterShowsIsSelectedAndARunningOneSpins() async {
    let model = await opened(
      HermesSessions(sessions: [session("a"), session("b", running: true)]),
      shownChat: "local:hermes_a")
    XCTAssertEqual(line(model, "session:a")?.selected, true)
    XCTAssertEqual(line(model, "session:b")?.busy, true)

    model.shownChatId = "local:hermes_b"
    XCTAssertEqual(line(model, "session:a")?.selected, false)
    XCTAssertEqual(line(model, "session:b")?.selected, true)
    XCTAssertEqual(model.changedRows, ["session:a", "session:b"])
  }

  func testOpeningASessionHandsItToFlutterAndSpinsUntilItAnswers() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    var answer: CheckedContinuation<DrawerHandOffOutcome, Never>?
    model.handOff = { [weak self] request in
      self?.handedOff.append(request)
      return await withCheckedContinuation { answer = $0 }
    }

    let opening = Task { await model.open("a") }
    await settle()
    XCTAssertEqual(handedOff, [.openHermesSession("a")])
    XCTAssertEqual(line(model, "session:a")?.opening, true)
    answer?.resume(returning: .committed)
    await opening.value
    XCTAssertEqual(line(model, "session:a")?.opening, false)
  }

  // MARK: Scheduled Agents

  func testScheduledAgentsSaysLoadingThenHowManyOfTheSchedulesAreOn() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true))
    host.hold(Methods.HermesJobs.self)
    host.answer(
      Methods.HermesJobs.self,
      HermesJobs(jobs: [job("a"), job("b", enabled: false), job("c")]))
    let model = await opened(HermesSessions(sessions: [session("a")]))

    // Above the sessions, as Flutter's tab has it below Bots and Rooms.
    XCTAssertEqual(ids(model), ["scheduledAgents", "header:conversations", "session:a"])
    XCTAssertEqual(summary(model), HermesSchedulesSummary(kind: .loading, active: 0, total: 0))
    host.release(Methods.HermesJobs.self)
    await settle()
    XCTAssertEqual(summary(model), HermesSchedulesSummary(kind: .active, active: 2, total: 3))
    XCTAssertEqual(model.changedRows, ["scheduledAgents"])
  }

  func testScheduledAgentsWithNoSchedulesOrThatCannotBeReadSaysSo() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true))
    host.answer(Methods.HermesJobs.self, HermesJobs())
    var model = await opened(HermesSessions())
    XCTAssertEqual(ids(model), ["scheduledAgents", "empty"])
    XCTAssertEqual(summary(model)?.kind, HermesSchedulesSummary.Kind.none)

    host.fail(Methods.HermesJobs.self, .daemonUnavailable)
    model = await opened(HermesSessions())
    XCTAssertEqual(summary(model)?.kind, .unavailable)

    // A read that fails after one that worked keeps what it said.
    host.answer(Methods.HermesJobs.self, HermesJobs(jobs: [job("a")]))
    model = await opened(HermesSessions())
    host.fail(Methods.HermesJobs.self, .daemonUnavailable)
    await model.refresh()
    XCTAssertEqual(summary(model), HermesSchedulesSummary(kind: .active, active: 1, total: 1))
    XCTAssertNil(model.failure, "the pull's sessions were read")
  }

  /// Hidden only when the server says it has no jobs, as `hermesJobsOffered`
  /// has it; asked again when another connection comes into use.
  func testScheduledAgentsIsHiddenWhenTheServerHasNoJobs() async {
    host.answer(Methods.HermesJobs.self, HermesJobs(jobs: [job("a")]))
    let model = await opened(HermesSessions(sessions: [session("a")]))
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
    XCTAssertEqual(host.count(Methods.HermesJobs.self), 0, "no jobs are asked for")

    // A change on the same connection does not ask its status again.
    host.send(.hermesChanged(HermesChanged(connection: "first")), named: "hermes.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.HermesStatus.self), 1)

    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "second"))
    host.send(.hermesChanged(HermesChanged(connection: "second")), named: "hermes.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.HermesStatus.self), 2)
    XCTAssertEqual(ids(model), ["scheduledAgents", "header:conversations", "session:a"])
    XCTAssertEqual(summary(model)?.total, 1)

    // One that cannot be read keeps what the last one said, and the jobs
    // shown while they are read again.
    host.fail(Methods.HermesStatus.self, .daemonUnavailable)
    host.hold(Methods.HermesJobs.self)
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(summary(model), HermesSchedulesSummary(kind: .active, active: 1, total: 1))
    host.release(Methods.HermesJobs.self)
    await settle()

    // A search shows its hits alone.
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("a")]))
    model.search("tide")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(ids(model), ["hit:a"])
  }

  /// Until the server says it has no jobs, as Flutter's tab assumes them
  /// while its capabilities are not read.
  func testScheduledAgentsShowsWhileTheStatusCannotBeRead() async {
    host.fail(Methods.HermesStatus.self, .daemonUnavailable)
    host.answer(Methods.HermesJobs.self, HermesJobs(jobs: [job("a")]))
    let model = await opened(HermesSessions(sessions: [session("a")]))
    XCTAssertEqual(summary(model)?.total, 1)

    // The pull asks it again.
    host.answer(Methods.HermesStatus.self, status(jobs: false))
    await model.refresh()
    XCTAssertEqual(host.count(Methods.HermesStatus.self), 2)
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
  }

  func testAPullReadsTheJobsAgain() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true))
    host.answer(Methods.HermesJobs.self, HermesJobs(jobs: [job("a")]))
    let model = await opened(HermesSessions(sessions: [session("a")]))
    XCTAssertEqual(summary(model)?.total, 1)

    host.answer(Methods.HermesJobs.self, HermesJobs(jobs: [job("a"), job("b", enabled: false)]))
    await model.refresh()

    XCTAssertEqual(host.count(Methods.HermesJobs.self), 2)
    XCTAssertEqual(host.count(Methods.HermesStatus.self), 1, "the status is not asked again")
    XCTAssertEqual(summary(model), HermesSchedulesSummary(kind: .active, active: 1, total: 2))
  }

  func testScheduledAgentsHandsOffToTheJobsSheet() async {
    let model = made()
    await model.openScheduledAgents()
    XCTAssertEqual(handedOff, [.openScheduledAgents])
  }

  func testNewChatStartsAHermesChat() async {
    let model = made()
    await model.newChat()
    XCTAssertEqual(handedOff, [.newHermesChat])
  }

  // MARK: Bots

  /// A 1×1 PNG, as Hermes sends a bot's picture.
  static let picture =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

  private func bot(_ name: String, chats: [String] = [], picture: Bool = false) -> HermesBotDto {
    HermesBotDto(
      name: name, title: "Lark \(name)", sessionId: chats.first, sessionIds: chats,
      hasAvatar: picture, shape: "cloud", color: "#14b8a6")
  }

  private func roster(_ bots: HermesBotDto..., connection: String = "first") -> HermesBots {
    HermesBots(available: !bots.isEmpty, bots: bots, connection: connection)
  }

  private func botLine(_ model: HermesSessionsModel, _ name: String) -> HermesBotLine? {
    guard case .bot(let line)? = model.row("bot:\(name)") else { return nil }
    return line
  }

  func testBotsComeFirstWithTheirCountOnlyWhenTheGatewayHasSome() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true))
    host.answer(Methods.HermesJobs.self, HermesJobs())
    host.answer(Methods.HermesBotsList.self, roster(bot("a"), bot("b")))
    let model = await opened(HermesSessions(sessions: [session("s")]))
    // Above Scheduled Agents, as Flutter's tab has them.
    XCTAssertEqual(
      ids(model),
      ["header:bots", "bot:a", "bot:b", "scheduledAgents", "header:conversations", "session:s"])
    XCTAssertEqual(model.row("header:bots"), .header(.bots, count: 2, open: true))
    XCTAssertEqual(botLine(model, "a")?.title, "Lark a")

    // A search shows its hits alone.
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("s")]))
    model.search("tide")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(ids(model), ["hit:s"])
    model.search("")

    // None: an API server, or a gateway without Bot Mode.
    host.answer(Methods.HermesBotsList.self, HermesBots())
    await model.refresh()
    XCTAssertEqual(ids(model), ["scheduledAgents", "header:conversations", "session:s"])
  }

  func testTheBotsSectionOpensAndClosesAndTheAppsPreferencesKeepIt() async {
    host.answer(Methods.SettingsGetApp.self, AppPreferences(hermesShowBots: false))
    host.answer(Methods.HermesBotsList.self, roster(bot("a")))
    let model = await opened(HermesSessions(sessions: [session("s")]))
    XCTAssertEqual(ids(model), ["header:bots", "header:conversations", "session:s"])
    XCTAssertEqual(model.row("header:bots"), .header(.bots, count: 1, open: false))

    model.toggleBots()
    XCTAssertEqual(ids(model), ["header:bots", "bot:a", "header:conversations", "session:s"])
    model.toggleBots()
    await settle()
    XCTAssertEqual(ids(model), ["header:bots", "header:conversations", "session:s"])
    XCTAssertEqual(
      host.params(Methods.SettingsSetApp.self),
      [AppPreferencesPatch(hermesShowBots: true), AppPreferencesPatch(hermesShowBots: false)])

    // Flutter's sidebar opened it: the app's preferences say so.
    host.answer(Methods.SettingsGetApp.self, AppPreferences(hermesShowBots: true))
    host.send(.settingsChanged, named: "settings.changed")
    await model.settled()
    XCTAssertEqual(model.row("header:bots"), .header(.bots, count: 1, open: true))

    // A read that began before a tap here does not undo the tap.
    host.hold(Methods.SettingsGetApp.self)
    host.send(.settingsChanged, named: "settings.changed")
    await settle()
    model.toggleBots()
    host.release(Methods.SettingsGetApp.self)
    await model.settled()
    XCTAssertEqual(model.row("header:bots"), .header(.bots, count: 1, open: false))
  }

  func testABotIsTintedWhileAnyOfItsChatsShows() async {
    host.answer(
      Methods.HermesBotsList.self,
      roster(bot("a", chats: ["root-a", "tip-a"]), bot("b", chats: ["root-b"])))
    let model = await opened(
      HermesSessions(sessions: [session("s")]), shownChat: "local:hermes_tip-a")
    XCTAssertEqual(botLine(model, "a")?.selected, true, "its older chat id")
    XCTAssertEqual(botLine(model, "b")?.selected, false)

    model.shownChatId = "local:hermes_root-b"
    XCTAssertEqual(botLine(model, "a")?.selected, false)
    XCTAssertEqual(botLine(model, "b")?.selected, true)
    XCTAssertEqual(model.changedRows, ["bot:a", "bot:b"])

    // Another backend's chat with the same id is not the bot's.
    model.shownChatId = "root-b"
    XCTAssertEqual(botLine(model, "b")?.selected, false)
  }

  func testOpeningABotHandsItOffAndOnlyTheLastPickSpins() async {
    host.answer(Methods.HermesBotsList.self, roster(bot("a"), bot("b")))
    let model = await opened(HermesSessions(sessions: [session("s")]))
    var answers: [CheckedContinuation<DrawerHandOffOutcome, Never>] = []
    model.handOff = { [weak self] request in
      self?.handedOff.append(request)
      return await withCheckedContinuation { answers.append($0) }
    }

    let first = Task { await model.openBot("a") }
    await settle()
    XCTAssertEqual(botLine(model, "a")?.opening, true)
    let second = Task { await model.openBot("b") }
    await settle()
    XCTAssertEqual(botLine(model, "a")?.opening, false)
    XCTAssertEqual(botLine(model, "b")?.opening, true)
    let third = Task { await model.open("s") }
    await settle()
    XCTAssertEqual(botLine(model, "b")?.opening, false)
    XCTAssertEqual(line(model, "session:s")?.opening, true)
    XCTAssertEqual(handedOff, [.openHermesBot("a"), .openHermesBot("b"), .openHermesSession("s")])

    // The older picks' answers change nothing.
    answers[0].resume(returning: .cancelled)
    answers[1].resume(returning: .cancelled)
    _ = await first.value
    _ = await second.value
    XCTAssertEqual(line(model, "session:s")?.opening, true)
    answers[2].resume(returning: .committed)
    await third.value
    XCTAssertEqual(line(model, "session:s")?.opening, false)

    // A bot that does not open: Flutter says why, under the drawer, which
    // goes; the row stops.
    let failing = Task { await model.openBot("a") }
    await settle()
    answers[3].resume(returning: .failed)
    let outcome = await failing.value
    XCTAssertEqual(outcome, .failed)
    XCTAssertTrue(outcome.closesDrawer)
    XCTAssertEqual(botLine(model, "a")?.opening, false)
  }

  func testTheRosterIsReadWhenTheHistoryShowsOnAPullAndForAnotherConnection() async {
    host.answer(Methods.HermesBotsList.self, roster(bot("a")))
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("s")]))
    let model = made()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 0, "not before the history shows")
    model.activate()
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 1)

    // Sessions changing on the same connection read no roster: it is not
    // polled either.
    host.send(.hermesChanged(HermesChanged(connection: "first")), named: "hermes.changed")
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 1)

    host.answer(Methods.HermesBotsList.self, roster(bot("a"), bot("b")))
    await model.refresh()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 2, "a pull reads it")
    XCTAssertEqual(model.row("header:bots"), .header(.bots, count: 2, open: true))

    host.answer(Methods.HermesBotsList.self, roster(bot("c"), connection: "second"))
    host.send(.hermesChanged(HermesChanged(connection: "second")), named: "hermes.changed")
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 3, "another connection's")
    XCTAssertEqual(ids(model).filter { $0.hasPrefix("bot:") }, ["bot:c"])

    host.emit(.connected(ChatListModelTests.handshake))
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesBotsList.self), 4, "a new session's")

    // A failed read keeps the bots shown.
    host.fail(Methods.HermesBotsList.self, .daemonUnavailable)
    await model.refresh()
    XCTAssertEqual(ids(model).filter { $0.hasPrefix("bot:") }, ["bot:c"])
  }

  func testAPictureIsReadOnceWhileTheSectionIsOpenAndOneThatFailsKeepsTheShape() async {
    host.answer(Methods.SettingsGetApp.self, AppPreferences(hermesShowBots: false))
    host.answer(
      Methods.HermesBotsList.self,
      roster(bot("a", picture: true), bot("b", picture: true), bot("c")))
    host.answer(
      Methods.HermesBotsAvatar.self,
      HermesBotAvatar(name: "a", image: Self.picture),
      HermesBotAvatar(name: "b", image: "data:image/png;base64,bm90IGEgcGljdHVyZQ=="))
    let model = await opened(HermesSessions(sessions: [session("s")]))
    XCTAssertEqual(host.count(Methods.HermesBotsAvatar.self), 0, "none while closed")

    model.toggleBots()
    await model.settled()
    XCTAssertEqual(host.params(Methods.HermesBotsAvatar.self).map(\.name), ["a", "b"])
    XCTAssertEqual(host.params(Methods.HermesBotsAvatar.self).map(\.connection), ["first", "first"])
    XCTAssertEqual(botLine(model, "a")?.hasPicture, true)
    XCTAssertNotNil(model.picture("a"))
    XCTAssertEqual(botLine(model, "b")?.hasPicture, false, "not a picture: the shape")
    XCTAssertEqual(botLine(model, "c")?.hasPicture, false)

    // Kept for the drawer's life: a pull, or closing and opening, asks none.
    await model.refresh()
    model.toggleBots()
    model.toggleBots()
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesBotsAvatar.self), 2)
    XCTAssertNotNil(model.picture("a"))

    // A bot that no longer has one draws its shape.
    host.answer(Methods.HermesBotsList.self, roster(bot("a"), bot("b", picture: true), bot("c")))
    await model.refresh()
    XCTAssertNil(model.picture("a"))
    XCTAssertEqual(botLine(model, "a")?.hasPicture, false)
  }

  func testAPictureReadForABotThatNoLongerHasOneIsNotShown() async {
    host.answer(Methods.SettingsGetApp.self, AppPreferences(hermesShowBots: false))
    host.answer(Methods.HermesBotsList.self, roster(bot("a", picture: true)))
    host.answer(
      Methods.HermesBotsAvatar.self, HermesBotAvatar(name: "a", image: Self.picture))
    let model = await opened(HermesSessions(sessions: [session("s")]))
    host.hold(Methods.HermesBotsAvatar.self)
    model.toggleBots()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesBotsAvatar.self), 1, "its picture is on its way")

    // The picture is taken away meanwhile, and the roster read again.
    host.answer(Methods.HermesBotsList.self, roster(bot("a")))
    let pulled = Task { await model.refresh() }
    await settle()
    host.release(Methods.HermesBotsAvatar.self)
    await pulled.value
    await model.settled()
    XCTAssertNil(model.picture("a"))
    XCTAssertEqual(botLine(model, "a")?.hasPicture, false)
  }

  // MARK: Search

  private func hit(_ id: String) -> HermesSessionSearchHitDto {
    HermesSessionSearchHitDto(sessionId: id, chatId: "local:hermes_\(id)", title: "Ferry \(id)")
  }

  func testSearchWaitsForTypingToPauseAndAsksHermesWithTheTitleFallback() async {
    let model = await opened(HermesSessions(sessions: [session("a", pinned: true)]))
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(hits: [hit("a"), hit("x")], titlesOnly: .noServerSearch))

    model.search("  ferry ")
    await settle()
    XCTAssertEqual(ids(model), ["search:status"])
    XCTAssertEqual(model.searchState, .searching)
    XCTAssertEqual(host.count(Methods.HermesSessionsSearch.self), 0)
    XCTAssertEqual(clock.asked, [HermesSessionsModel.searchDelay])

    clock.advance()
    await settle()
    let asked = host.params(Methods.HermesSessionsSearch.self)
    XCTAssertEqual(asked.map(\.query), ["ferry"])
    XCTAssertEqual(asked.map(\.matchTitles), [true])
    XCTAssertEqual(ids(model), ["titlesOnly", "hit:a", "hit:x"])
    XCTAssertEqual(model.row("titlesOnly"), .titlesOnly(.noServerSearch))
    XCTAssertEqual(line(model, "hit:a")?.session.pinned, true, "a listed session as the list has it")
    XCTAssertEqual(line(model, "hit:x")?.session.listTitle, "Ferry x")

    model.search("")
    XCTAssertEqual(model.searchState, .idle)
    XCTAssertEqual(ids(model), ["header:pinned", "session:a"])
  }

  func testANewerSearchOvertakesAnOlderOneWhicheverAnswersFirst() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.hold(Methods.HermesSessionsSearch.self)
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(hits: [hit("old")], offered: true),
      HermesSessionSearchResults(hits: [hit("new")], offered: true))

    model.search("fe")
    await settle()
    clock.advance()
    await settle()
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessionsSearch.self), 2)

    host.release(Methods.HermesSessionsSearch.self, newest: true)
    await settle()
    XCTAssertEqual(ids(model), ["hit:new"])
    host.release(Methods.HermesSessionsSearch.self)
    await settle()
    XCTAssertEqual(ids(model), ["hit:new"], "the older answer, landing last, is dropped")
  }

  func testASearchWithNoHitsOrThatFailsSaysSo() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(offered: true))
    model.search("kite")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.row("search:status"), .searchStatus(.empty))

    host.fail(Methods.HermesSessionsSearch.self, .daemonUnavailable)
    model.search("kites")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.row("search:status"), .searchStatus(.failed))
  }

  // MARK: Actions

  func testTheMenuIsFluttersAndAnArchivedSessionCannotBePinned() {
    XCTAssertEqual(
      hermesRowActions(session("a")), [.pin, .archive, .hide, .fork, .rename, .delete])
    XCTAssertEqual(
      hermesRowActions(session("a", pinned: true)), [.unpin, .archive, .hide, .fork, .rename, .delete])
    XCTAssertEqual(
      hermesRowActions(session("a", archived: true)), [.unarchive, .hide, .fork, .rename, .delete])
  }

  func testArchivingTakesTheRowOffAtOnceAndAFailurePutsItBack() async {
    let model = await opened(HermesSessions(sessions: [session("a"), session("b")]))
    host.hold(Methods.HermesSessionsUpdate.self)
    host.fail(Methods.HermesSessionsUpdate.self, .daemonUnavailable)

    let archiving = Task { await model.setArchived("a", true) }
    await settle()
    XCTAssertEqual(ids(model), ["header:conversations", "session:b"])
    host.release(Methods.HermesSessionsUpdate.self)
    await archiving.value
    XCTAssertEqual(ids(model), ["header:conversations", "session:a", "session:b"])
    XCTAssertEqual(model.failure, .update)
    XCTAssertEqual(host.params(Methods.HermesSessionsUpdate.self).map(\.archived), [true])
  }

  func testPinHideRenameForkAndDeleteAskTheHostAndShowItsAnswer() async {
    let model = await opened(HermesSessions(sessions: [session("a"), session("b")]))
    host.answer(
      Methods.HermesSessionsUpdate.self, HermesSessions(sessions: [session("a", pinned: true), session("b")]),
      HermesSessions(sessions: [session("a", pinned: true)]))
    await model.setPinned("a", true)
    XCTAssertEqual(ids(model), ["header:pinned", "session:a", "header:conversations", "session:b"])

    await model.hide("b")
    XCTAssertEqual(host.params(Methods.HermesSessionsUpdate.self).last?.hidden, true)
    XCTAssertEqual(model.notice, .hidden)
    XCTAssertEqual(ids(model), ["header:pinned", "session:a"])

    host.answer(Methods.HermesRenameSession.self, HermesSessions(sessions: [session("a", pinned: true)]))
    await model.rename("a", to: "   ")
    XCTAssertEqual(host.count(Methods.HermesRenameSession.self), 0, "a blank name renames nothing")
    await model.rename("a", to: "  Harbour  ")
    XCTAssertEqual(host.params(Methods.HermesRenameSession.self).map(\.title), ["Harbour"])

    host.answer(Methods.HermesForkSession.self, session("a2"))
    host.answer(
      Methods.HermesSessions.self, HermesSessions(sessions: [session("a", pinned: true), session("a2")]))
    await model.fork("a")
    await model.settled()
    XCTAssertEqual(ids(model).last, "session:a2", "the copy is listed")

    host.answer(Methods.HermesDeleteSession.self, HermesSessions(sessions: [session("a2")]))
    await model.delete("a")
    XCTAssertEqual(host.params(Methods.HermesDeleteSession.self).map(\.id), ["a"])
    XCTAssertEqual(ids(model), ["header:conversations", "session:a2"])
  }

  func testAnActionWhileSearchingAsksTheSearchAgain() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("a")], offered: true))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    host.answer(Methods.HermesRenameSession.self, HermesSessions(sessions: [session("a")]))

    await model.rename("a", to: "Ferry times")

    XCTAssertEqual(host.count(Methods.HermesSessionsSearch.self), 2)
  }

  /// A hit deleted or hidden from here stays off the hits, even when a
  /// change overtakes the search asked after it; an archived one still
  /// matches, and stays.
  func testADeletedOrHiddenHitStaysOffWhenAChangeOvertakesTheSearchAfterIt() async {
    let model = await opened(HermesSessions(sessions: [session("a"), session("b"), session("c")]))
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(hits: [hit("a"), hit("b"), hit("c")], offered: true))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(ids(model), ["hit:a", "hit:b", "hit:c"])

    for (act, id) in [("delete", "a"), ("hide", "b"), ("archive", "c")] {
      host.hold(Methods.HermesSessionsSearch.self)
      let answer = HermesSessions(sessions: [session("a"), session("b"), session("c")])
      host.answer(Methods.HermesDeleteSession.self, answer)
      host.answer(Methods.HermesSessionsUpdate.self, answer)
      let acting = Task {
        switch act {
        case "delete": await model.delete(id)
        case "hide": await model.hide(id)
        default: await model.setArchived(id, true)
        }
      }
      await settle()
      // The search asked after the action is overtaken by a change.
      host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
      await settle()
      host.release(Methods.HermesSessionsSearch.self)
      await acting.value
      await model.settled()
    }
    XCTAssertEqual(ids(model), ["hit:c"])
    model.notice = nil
  }

  /// A hit no list holds is drawn from the hit, archived state included,
  /// so its menu offers Unarchive.
  func testAnArchivedHitNoListHoldsOffersUnarchive() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    var old = hit("old")
    old.archived = true
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [old], offered: true))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(line(model, "hit:old")?.actions, [.unarchive, .hide, .fork, .rename, .delete])
  }

  /// Pulled during a search, the lists are read again first, then the
  /// search: a title match reads the lists.
  func testPullingDuringASearchReadsTheListsThenTheSearch() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.answer(Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("a")], offered: true))
    model.search("ferry")
    await settle()
    clock.advance()
    await settle()
    let before = host.calls.count

    await model.refresh()

    XCTAssertEqual(
      host.calls.dropFirst(before).map(\.method),
      ["hermes.sessions", "hermes.bots.list", "hermes.sessions.search"])
  }

  /// A pull that fails with the list shown keeps the rows and says so.
  func testAFailedPullKeepsTheRowsAndSaysSo() async {
    let model = await opened(HermesSessions(sessions: [session("a")]))
    host.fail(Methods.HermesSessions.self, .daemonUnavailable)

    await model.refresh()

    XCTAssertEqual(model.content, .rows)
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
    XCTAssertEqual(model.failure, .refresh)

    // One that works says nothing.
    model.failure = nil
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    await model.refresh()
    XCTAssertNil(model.failure)
  }
}

/// Runs the shared cases of the core's Scheduled Agents rules
/// (`packages/conduit_core/test/fixtures/hermes_schedules_summary.json`),
/// the file the core's own test reads.
final class HermesSchedulesSummaryFixtureTests: XCTestCase {
  static let fixture = SidebarSectionsFixtureTests.fixture
    .deletingLastPathComponent()
    .appendingPathComponent("hermes_schedules_summary.json")

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      let jobs = (testCase["jobs"] as? [Bool])?.enumerated().map {
        HermesJobDto(id: "job-\($0.offset)", enabled: $0.element)
      }
      let summary = HermesSchedulesSummary(
        jobs: jobs, loading: testCase["loading"] as? Bool ?? false,
        failed: testCase["failed"] as? Bool ?? false)
      XCTAssertEqual(hermesJobsOffered(testCase["offered"] as? Bool), testCase["shown"] as? Bool, name)
      XCTAssertEqual("\(summary.kind)", testCase["kind"] as? String, name)
      XCTAssertEqual(summary.active, testCase["active"] as? Int, name)
      XCTAssertEqual(summary.total, testCase["total"] as? Int, name)
    }
  }
}

@MainActor
final class SidebarHistoryTests: XCTestCase {
  func testTheSwitcherShowsOnlyWithBothHistories() {
    let history = SidebarHistory(shown: DrawerShown(destinations: ["notes"]))
    XCTAssertFalse(history.offered)
    XCTAssertEqual(history.selected, .chats)

    history.show(DrawerShown(destinations: ["hermes", "notes"]))
    XCTAssertTrue(history.offered)

    history.show(DrawerShown(destinations: ["notes"], history: "hermes"))
    XCTAssertFalse(history.offered)
    XCTAssertEqual(history.selected, .chats, "without Hermes the chats show, as Flutter falls back")
  }

  func testOpensOnTheHistoryFlutterLastChose() {
    let history = SidebarHistory(shown: DrawerShown(destinations: ["hermes"], history: "hermes"))
    XCTAssertEqual(history.selected, .hermes)
  }

  func testAChoiceHereIsToldToFlutterAndHoldsUntilFlutterReportsIt() {
    let history = SidebarHistory(shown: DrawerShown(destinations: ["hermes"]))
    var told: [SidebarHistory.Kind] = []
    history.onChoose = { told.append($0) }

    history.choose(.hermes)
    XCTAssertEqual(history.selected, .hermes)
    XCTAssertEqual(told, [.hermes])
    history.choose(.hermes)
    XCTAssertEqual(told, [.hermes], "the history showing is not chosen again")

    // A report sent before Flutter took the choice does not flip it back.
    history.show(DrawerShown(chatId: "c1", destinations: ["hermes"], history: "chats"))
    XCTAssertEqual(history.selected, .hermes)
    history.show(DrawerShown(chatId: "c1", destinations: ["hermes"], history: "hermes"))
    XCTAssertEqual(history.selected, .hermes)

    // Once Flutter has it, what Flutter says next stands.
    history.show(DrawerShown(chatId: "c1", destinations: ["hermes"], history: "chats"))
    XCTAssertEqual(history.selected, .chats)
  }

  func testKeyboardShortcutsActOnTheHistoryShowing() {
    let history = SidebarHistory(shown: DrawerShown(destinations: ["hermes", "notes", "terminal"]))
    func act(_ key: DrawerShortcut) -> DrawerShortcutAction? {
      history.shortcut(key, searchOpen: false, archivedShown: false)
    }
    XCTAssertEqual(act(.newChat), .newChat(.chats))
    XCTAssertEqual(act(.search), .search)
    XCTAssertEqual(act(.settings), .settings)
    // Command-1 on: the sidebar's tabs in the core's order, the chats first.
    // The two histories show in the panel; the others open their pages.
    XCTAssertEqual(act(.tab(0)), .history(.chats))
    XCTAssertEqual(act(.tab(1)), .history(.hermes))
    XCTAssertEqual(act(.tab(2)), .destination("notes"))
    XCTAssertEqual(act(.tab(3)), .destination("terminal"))
    XCTAssertNil(act(.tab(4)), "no fifth tab")

    history.choose(.hermes)
    XCTAssertEqual(act(.newChat), .newChat(.hermes), "a new Hermes chat, as the Hermes history's button")

    history.show(DrawerShown(destinations: ["notes"]))
    XCTAssertEqual(act(.newChat), .newChat(.chats))
    XCTAssertEqual(act(.tab(1)), .destination("notes"), "without Hermes the numbers move up")
    XCTAssertNil(act(.tab(2)))
  }

  func testEscapeClosesTheTopLayerFirst() {
    let history = SidebarHistory(shown: DrawerShown())
    XCTAssertEqual(history.shortcut(.escape, searchOpen: true, archivedShown: true), .leaveArchived)
    XCTAssertEqual(history.shortcut(.escape, searchOpen: true, archivedShown: false), .closeSearch)
    XCTAssertEqual(history.shortcut(.escape, searchOpen: false, archivedShown: false), .closeDrawer)
  }

  func testTheStatusBarScrollsTheListShowing() {
    XCTAssertEqual(SidebarHistory.statusBarList(showing: .chats, archivedShown: false), .chats)
    XCTAssertEqual(SidebarHistory.statusBarList(showing: .hermes, archivedShown: false), .hermes)
    XCTAssertEqual(
      SidebarHistory.statusBarList(showing: .chats, archivedShown: true), .archived,
      "the Archived panel lies over the chats, which stay on screen under it")
  }
}

/// The bot faces Flutter, the Mac and the native list draw, by the shared
/// cases the core's `hermes_bot_face_test.dart` runs.
final class HermesBotFaceFixtureTests: XCTestCase {
  static let fixture = SidebarSectionsFixtureTests.fixture
    .deletingLastPathComponent()
    .appendingPathComponent("hermes_bot_faces.json")

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 20, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      let rgb = hermesBotFaceColor(try XCTUnwrap(testCase["color"] as? String))
      XCTAssertEqual(
        hermesBotFace(try XCTUnwrap(testCase["shape"] as? String)).rawValue,
        testCase["face"] as? String, name)
      XCTAssertEqual(String(format: "%06x", rgb), testCase["rgb"] as? String, name)
      XCTAssertEqual(hermesBotFaceIsDark(rgb), testCase["dark"] as? Bool, name)
    }
  }

  @MainActor
  func testAPictureIsDecodedSmallAndAnythingElseIsNone() {
    XCTAssertEqual(hermesBotPicture(HermesSessionsModelTests.picture)?.width, 1)
    XCTAssertNil(hermesBotPicture("data:image/png;base64,bm90IGEgcGljdHVyZQ=="))
    XCTAssertNil(hermesBotPicture("https://example.invalid/face.png"))
    XCTAssertNil(hermesBotPicture("data:text/plain;base64,aGVsbG8="))
  }
}
