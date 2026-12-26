import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

private func connection(_ id: String, _ name: String) -> HermesConnectionDto {
  HermesConnectionDto(id: id, name: name, baseUrl: "https://\(id).example")
}

private func saved(_ connections: HermesConnectionDto..., active: String?) -> HermesConnections {
  HermesConnections(enabled: true, activeId: active, connections: connections)
}

private let greenhouse = connection("g", "Greenhouse")
private let orchard = connection("o", "Orchard")

@MainActor
final class HermesConnectionsModelTests: XCTestCase {
  private var host: FakeHost!
  private var switched = 0
  private var onTheirWay = 0

  override func setUp() async throws {
    host = FakeHost()
    switched = 0
    onTheirWay = 0
  }

  private func heard(_ model: HermesConnectionsModel) {
    model.onSwitching = { [weak self] in self?.onTheirWay += 1 }
    model.onSwitched = { [weak self] in self?.switched += 1 }
  }

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func opened(_ first: HermesConnections) async -> HermesConnectionsModel {
    host.answer(Methods.HermesConnectionsList.self, first)
    let model = HermesConnectionsModel(client: host)
    heard(model)
    model.activate()
    await model.settled()
    return model
  }

  private func changed() async {
    host.send(.hermesChanged(HermesChanged()), named: "hermes.changed")
    await settle()
  }

  func testThePillShowsOnlyWithAnotherConnectionToSwitchTo() async {
    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, active: "g"))
    let model = HermesConnectionsModel(client: host)
    heard(model)
    await settle()
    XCTAssertEqual(
      host.count(Methods.HermesConnectionsList.self), 0, "nothing asked until the history shows")

    model.activate()
    await model.settled()
    XCTAssertEqual(model.current?.name, "Greenhouse")
    XCTAssertFalse(model.offered, "one connection: nothing to switch to")

    // Another saved, in Settings: Hermes says something changed.
    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, active: "g"))
    await changed()
    XCTAssertEqual(host.count(Methods.HermesConnectionsList.self), 2)
    XCTAssertTrue(model.offered)
    XCTAssertEqual(model.current?.name, "Greenhouse")
    XCTAssertEqual(switched, 0, "another saved is not another in use")

    // None in use names nothing, and the list hears that its connection went.
    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, active: nil))
    await changed()
    XCTAssertFalse(model.offered)
    XCTAssertEqual(switched, 1)
    XCTAssertEqual(onTheirWay, 0)
  }

  func testASwitchActivatesThePickAndTheListHearsOfIt() async {
    let model = await opened(saved(greenhouse, orchard, active: "g"))
    host.hold(Methods.HermesConnectionsActivate.self)
    host.answer(Methods.HermesConnectionsActivate.self, saved(greenhouse, orchard, active: "o"))

    let switching = Task { await model.choose("o") }
    await settle()
    XCTAssertEqual(host.params(Methods.HermesConnectionsActivate.self).map(\.id), ["o"])
    XCTAssertEqual(model.current?.name, "Orchard", "the pill names the pick while it is on its way")
    XCTAssertEqual(onTheirWay, 1, "the list hears at once: its rows are the last connection's")
    XCTAssertEqual(switched, 0)

    host.release(Methods.HermesConnectionsActivate.self)
    await switching.value
    XCTAssertEqual(model.activeId, "o")
    XCTAssertNil(model.picked)
    XCTAssertEqual(switched, 1, "the sessions list is told once")
    XCTAssertFalse(model.switchFailed)

    // The change Hermes announces after it is not another switch.
    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, active: "o"))
    await changed()
    await model.settled()
    XCTAssertEqual(switched, 1)

    // The connection in use, picked again, asks nothing.
    await model.choose("o")
    XCTAssertEqual(host.count(Methods.HermesConnectionsActivate.self), 1)
  }

  func testTheConnectionsAreNotReadWhileAPickIsOnItsWay() async {
    let model = await opened(saved(greenhouse, orchard, active: "g"))
    host.hold(Methods.HermesConnectionsActivate.self)
    host.answer(Methods.HermesConnectionsActivate.self, saved(greenhouse, orchard, active: "o"))
    let picking = Task { await model.choose("o") }
    await settle()

    // A read sent now could still see the last connection in use, and
    // answer after the switch as if it were the later word.
    await changed()
    XCTAssertEqual(host.count(Methods.HermesConnectionsList.self), 1)

    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, active: "o"))
    host.release(Methods.HermesConnectionsActivate.self)
    await picking.value
    await model.settled()
    XCTAssertEqual(model.current?.name, "Orchard")
    XCTAssertEqual(host.count(Methods.HermesConnectionsList.self), 2, "read once the pick has ended")
    XCTAssertEqual(switched, 1)
  }

  func testAFailedSwitchPutsThePillBackAndSaysSo() async {
    let model = await opened(saved(greenhouse, orchard, active: "g"))
    host.fail(Methods.HermesConnectionsActivate.self, .internal)

    await model.choose("o")
    XCTAssertTrue(model.switchFailed)
    XCTAssertEqual(model.current?.name, "Greenhouse")
    await model.settled()
    XCTAssertEqual(
      host.count(Methods.HermesConnectionsList.self), 2, "which one is in use is read again")
    XCTAssertEqual(model.current?.name, "Greenhouse")
    XCTAssertEqual(onTheirWay, 1)
    XCTAssertEqual(switched, 1, "the list reads again, for the connection still in use")
  }

  func testASwitchMadeElsewhereIsHeard() async {
    let model = await opened(saved(greenhouse, orchard, active: "g"))
    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, active: "o"))
    await changed()
    await model.settled()
    XCTAssertEqual(model.current?.name, "Orchard")
    XCTAssertEqual(switched, 1)
  }

  func testALaterPickWins() async {
    let third = connection("t", "Toolshed")
    let model = await opened(saved(greenhouse, orchard, third, active: "g"))
    host.hold(Methods.HermesConnectionsActivate.self)
    host.answer(
      Methods.HermesConnectionsActivate.self, saved(greenhouse, orchard, third, active: "o"),
      saved(greenhouse, orchard, third, active: "t"))

    let first = Task { await model.choose("o") }
    await settle()
    let second = Task { await model.choose("t") }
    await settle()
    XCTAssertEqual(model.current?.name, "Toolshed")
    host.release(Methods.HermesConnectionsActivate.self, newest: true)
    await second.value
    XCTAssertEqual(switched, 0, "the older pick is still on its way to the host")
    host.release(Methods.HermesConnectionsActivate.self)
    await first.value
    XCTAssertEqual(model.current?.name, "Toolshed", "the older answer does not overtake")
    XCTAssertEqual(switched, 1, "the list is told once, when both have ended")
  }

  func testALaterPickThatFailsDoesNotEndTheSwitchWhileAnOlderOneIsOnItsWay() async {
    let third = connection("t", "Toolshed")
    let model = await opened(saved(greenhouse, orchard, third, active: "g"))
    host.hold(Methods.HermesConnectionsActivate.self)
    host.answers[Methods.HermesConnectionsActivate.name] = [
      .success(saved(greenhouse, orchard, third, active: "o")),
      .failure(RpcError(code: .internal, debugMessage: "refused")),
    ]

    let first = Task { await model.choose("o") }
    await settle()
    let second = Task { await model.choose("t") }
    await settle()
    host.release(Methods.HermesConnectionsActivate.self, newest: true)
    await second.value
    await settle()
    XCTAssertTrue(model.switchFailed)
    XCTAssertEqual(model.current?.name, "Greenhouse", "not the connection that was refused")
    XCTAssertEqual(switched, 0, "the host may still be switching to the older pick")
    XCTAssertEqual(host.count(Methods.HermesConnectionsList.self), 1, "and nothing is read yet")

    host.answer(Methods.HermesConnectionsList.self, saved(greenhouse, orchard, third, active: "o"))
    host.release(Methods.HermesConnectionsActivate.self)
    await first.value
    await model.settled()
    XCTAssertEqual(model.current?.name, "Orchard", "what the host has in use")
    XCTAssertEqual(switched, 1)
    XCTAssertEqual(
      host.count(Methods.HermesConnectionsList.self), 2, "which one is in use is read again")
  }

  func testTheSummaryJoinsKindHostAndPlainHttp() {
    let strings = ConduitStrings(languageTag: "en")
    XCTAssertEqual(
      hermesConnectionSummary(
        HermesConnectionDto(
          id: "a", name: "A", baseUrl: "https://Gate.Example/v1", mode: "desktop"),
        strings),
      "Desktop Gateway · gate.example")
    XCTAssertEqual(
      hermesConnectionSummary(
        HermesConnectionDto(
          id: "b", name: "B", baseUrl: "http://agent.example:8642", plainHttp: true),
        strings),
      "Responses API · agent.example · Not encrypted")
    XCTAssertEqual(
      hermesConnectionSummary(HermesConnectionDto(id: "c", name: "C"), strings), "Responses API")
  }
}

/// Runs the shared cases of the core's connection summary
/// (`packages/conduit_core/test/fixtures/hermes_connection_summary.json`).
/// Whether a connection is unencrypted is the host's to say, by the core's
/// rule: it comes with the connection.
final class HermesConnectionSummaryFixtureTests: XCTestCase {
  static let fixture = SidebarSectionsFixtureTests.fixture
    .deletingLastPathComponent()
    .appendingPathComponent("hermes_connection_summary.json")

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      let parts = hermesConnectionSummaryParts(
        HermesConnectionDto(
          id: "c1", name: "Greenhouse", baseUrl: try XCTUnwrap(testCase["baseUrl"] as? String),
          mode: try XCTUnwrap(testCase["mode"] as? String),
          plainHttp: try XCTUnwrap(testCase["plainHttp"] as? Bool)))
      XCTAssertEqual(parts.desktopGateway, testCase["desktopGateway"] as? Bool, name)
      XCTAssertEqual(parts.host, testCase["host"] as? String, name)
    }
  }
}

/// What the Hermes sessions list does once another connection is in use.
@MainActor
final class HermesSessionsConnectionChangeTests: XCTestCase {
  private var host: FakeHost!
  private var clock: FakeClock!

  override func setUp() async throws {
    host = FakeHost()
    clock = FakeClock()
    // A server without jobs, unless a test offers them: no Scheduled Agents.
    host.answer(Methods.HermesStatus.self, status(jobs: false, connection: "first"))
    // And without bots, unless a test gives some.
    host.answer(Methods.HermesBotsList.self, HermesBots())
    // Nor rooms.
    host.answer(Methods.HermesRoomsList.self, HermesRooms(connection: "first"))
    host.answer(Methods.HermesRoomsUnlist.self, OkResult(ok: true))
  }

  private func rooms(_ ids: String..., connection: String) -> HermesRooms {
    HermesRooms(
      available: true, canCreate: true,
      rooms: ids.map { HermesRoomDto(id: $0, name: "Potting shed \($0)") }, connection: connection)
  }

  private func roster(_ names: String..., connection: String) -> HermesBots {
    HermesBots(
      available: true,
      bots: names.map { HermesBotDto(name: $0, title: "Lark \($0)", hasAvatar: true) },
      connection: connection)
  }

  private func status(jobs: Bool, connection: String) -> HermesStatus {
    HermesStatus(
      configured: true, reachable: true, capabilities: HermesCapabilitiesDto(jobs: jobs),
      connection: connection)
  }

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func session(_ id: String) -> HermesSessionDto {
    HermesSessionDto(
      id: id, chatId: "local:hermes_\(id)", title: "Seed list \(id)", listTitle: "Seed list \(id)")
  }

  private func opened(_ ids: String...) async -> HermesSessionsModel {
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: ids.map(session)))
    let model = HermesSessionsModel(client: host, wait: { [clock] in await clock!.wait($0) })
    model.onScreen = true
    await model.settled()
    return model
  }

  private func ids(_ model: HermesSessionsModel) -> [String] {
    model.sections.flatMap(\.rows).map(\.id)
  }

  private func hit(_ id: String) -> HermesSessionSearchHitDto {
    HermesSessionSearchHitDto(sessionId: id, chatId: "local:hermes_\(id)", title: "Seed list \(id)")
  }

  /// Schedules that could not be read are asked for again every so often
  /// while the history is on screen, and as it is next; not once they are.
  func testSchedulesThatCouldNotBeReadAreAskedForAgainWhileLookedAt() async {
    host.answer(
      Methods.HermesStatus.self,
      HermesStatus(configured: true, reachable: true, capabilities: HermesCapabilitiesDto(jobs: true)))
    host.fail(Methods.HermesJobs.self, .daemonUnavailable)
    let model = await opened("a")
    let asked = { self.host.count(Methods.HermesJobs.self) }
    XCTAssertEqual(asked(), 1)
    clock.advance()
    await settle()
    XCTAssertEqual(asked(), 2)

    // The host kept rows from an earlier read: shown, and still asked again.
    host.answer(
      Methods.HermesJobs.self,
      HermesJobs(jobs: [HermesJobDto(id: "a", name: "Tide report", enabled: true)], listFailed: true))
    clock.advance()
    await settle()
    XCTAssertEqual(asked(), 3)
    guard case .scheduledAgents(let kept)? = model.row("scheduledAgents") else { return XCTFail("no row") }
    XCTAssertEqual(kept.total, 1)

    // Off screen nobody looks, and the next look asks at once.
    model.onScreen = false
    clock.advance()
    await settle()
    XCTAssertEqual(asked(), 3)
    host.answer(
      Methods.HermesJobs.self,
      HermesJobs(jobs: [HermesJobDto(id: "a", name: "Tide report", enabled: true)]))
    model.onScreen = true
    await settle()
    XCTAssertEqual(asked(), 4)
    XCTAssertEqual(ids(model).first, "scheduledAgents")

    clock.advance()
    await settle()
    XCTAssertEqual(asked(), 4, "read: left alone")
  }

  /// A list that could not be read says so above the rows it had, the
  /// conversations' message for all of them, and is read again as the history
  /// comes on screen: not by itself, and not once it was read.
  func testListsThatCouldNotBeReadAreReadAgainAsTheHistoryComesOnScreen() async {
    let conversations = HermesSessions(sessions: [session("a")])
    host.answer(Methods.HermesBotsList.self, roster("wren", connection: "first"))
    host.answer(Methods.HermesRoomsList.self, rooms("r1", connection: "first"))
    let model = await opened("a")
    let read = [
      "header:bots", "bot:wren", "header:rooms", "room:r1", "header:conversations", "session:a",
    ]
    XCTAssertEqual(ids(model), read)

    host.fail(Methods.HermesSessions.self, .connectionFailed)
    host.fail(Methods.HermesBotsList.self, .connectionFailed)
    host.fail(Methods.HermesRoomsList.self, .connectionFailed)
    await model.refresh()
    XCTAssertEqual(
      ids(model),
      [
        "header:bots", "bot:wren", "header:rooms", "room:r1", "sessionsFailed", "header:conversations",
        "session:a",
      ])
    host.answer(Methods.HermesSessions.self, conversations)
    await model.refresh()
    XCTAssertEqual(
      ids(model),
      [
        "header:bots", "botsFailed", "bot:wren", "header:rooms", "roomsFailed", "room:r1",
        "header:conversations", "session:a",
      ])

    host.fail(Methods.HermesSessions.self, .connectionFailed)
    await model.refresh()
    let asked = { [self.host.count(Methods.HermesSessions.self), self.host.count(Methods.HermesBotsList.self)] }
    let before = asked()
    clock.advance()
    await settle()
    model.onScreen = false
    clock.advance()
    await settle()
    XCTAssertEqual(asked(), before)

    let roomsBefore = host.count(Methods.HermesRoomsList.self)
    host.answer(Methods.HermesSessions.self, conversations)
    host.answer(Methods.HermesBotsList.self, roster("wren", connection: "first"))
    host.answer(Methods.HermesRoomsList.self, rooms("r1", connection: "first"))
    model.onScreen = true
    await model.settled()
    XCTAssertEqual(asked(), before.map { $0 + 1 })
    XCTAssertEqual(host.count(Methods.HermesRoomsList.self), roomsBefore + 1)
    XCTAssertEqual(ids(model), read)
    model.onScreen = false
    model.onScreen = true
    await model.settled()
    XCTAssertEqual(asked(), before.map { $0 + 1 }, "read: left alone")
  }

  /// Having listed none before is no answer to the read that failed.
  func testAFailureIsSaidWhereNoneWereListedBefore() async {
    host.answer(Methods.HermesBotsList.self, HermesBots(connection: "first"))
    host.answer(Methods.HermesRoomsList.self, HermesRooms(connection: "first"))
    let model = await opened("a")
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])

    host.fail(Methods.HermesBotsList.self, .connectionFailed)
    host.answer(Methods.HermesRoomsList.self, HermesRooms(failed: true, connection: "first"))
    let failed = [
      "header:bots", "botsFailed", "header:rooms", "roomsFailed", "header:conversations", "session:a",
    ]
    await model.refresh()
    XCTAssertEqual(ids(model), failed)
    host.fail(Methods.HermesRoomsList.self, .connectionFailed)
    await model.refresh()
    XCTAssertEqual(ids(model), failed)
  }

  /// Retry reads only what failed, and once, however often it is tapped;
  /// leaving a search reads it too.
  func testRetryReadsWhatFailedOnce() async {
    host.answer(Methods.HermesBotsList.self, roster("wren", connection: "first"))
    host.fail(Methods.HermesRoomsList.self, .connectionFailed)
    let model = await opened("a")
    XCTAssertTrue(ids(model).contains("roomsFailed"))
    let asked = {
      [
        self.host.count(Methods.HermesSessions.self), self.host.count(Methods.HermesBotsList.self),
        self.host.count(Methods.HermesRoomsList.self),
      ]
    }
    let before = asked()
    host.hold(Methods.HermesRoomsList.self)
    model.retryRooms()
    model.retryRooms()
    let held = await host.untilHeld(Methods.HermesRoomsList.self)
    XCTAssertTrue(held)
    model.retryRooms()
    host.unhold(Methods.HermesRoomsList.self)
    host.release(Methods.HermesRoomsList.self)
    await model.settled()
    XCTAssertEqual(asked(), [before[0], before[1], before[2] + 1])

    model.search("harbour")
    host.answer(Methods.HermesRoomsList.self, rooms("r1", connection: "first"))
    model.search("")
    await model.settled()
    XCTAssertEqual(asked(), [before[0], before[1], before[2] + 2])
    XCTAssertFalse(ids(model).contains("roomsFailed"))
  }

  /// Where the host opens no session, every Retry in the list asks for one.
  func testEveryRetryReconnectsWhereTheHostOpensNoSession() async {
    host.fail(Methods.HermesBotsList.self, .connectionFailed)
    host.fail(Methods.HermesRoomsList.self, .connectionFailed)
    let model = await opened("a")
    XCTAssertTrue(ids(model).contains("botsFailed") && ids(model).contains("roomsFailed"))
    let asked = host.calls.count
    var reconnects = 0
    for state in [HostConnectionState.disconnected(.refused(.unavailable)), .disconnected(.handshakeFailed(.internal))] {
      host.state = state
      if case .disconnected(let why) = state { host.emit(.disconnected(why)) }
      for retry in [model.retry, model.retryArchived, model.retryBots, model.retryRooms] {
        retry()
        reconnects += 1
        XCTAssertEqual(host.reconnects, reconnects)
      }
    }
    await model.settled()
    XCTAssertEqual(host.calls.count, asked)
  }

  /// The conversations' failure speaks for the archived ones, which the same
  /// request reads, and goes with the next lists shown, an action's too.
  func testTheConversationsFailureIsSaidOnceAndGoesWithTheNextLists() async {
    host.answer(
      Methods.HermesSessions.self, HermesSessions(sessions: [session("a")], archivedFailed: true))
    let model = HermesSessionsModel(client: host, wait: { [clock] in await clock!.wait($0) })
    model.onScreen = true
    await model.settled()
    let kept = ["header:conversations", "session:a", "header:archived", "archivedFailed"]
    XCTAssertEqual(ids(model), kept)

    host.fail(Methods.HermesSessions.self, .connectionFailed)
    await model.refresh()
    XCTAssertEqual(ids(model), ["sessionsFailed", "header:conversations", "session:a"])

    host.answer(Methods.HermesSessionsUpdate.self, HermesSessions(sessions: [session("a")], archivedFailed: true))
    await model.setPinned(ref("a"), true)
    XCTAssertNil(model.loadError)
    XCTAssertEqual(ids(model), kept)
  }

  /// Another connection in use by then can have a session of the same id.
  func testEachActionNamesTheConnectionOfItsRow() async {
    let model = await opened("a")
    host.answer(Methods.HermesSessionsUpdate.self, HermesSessions())
    host.answer(Methods.HermesRenameSession.self, HermesSessions())
    host.answer(Methods.HermesForkSession.self, session("a2"))
    host.answer(Methods.HermesDeleteSession.self, HermesSessions())
    await model.setPinned(ref("a"), true)
    await model.setArchived(ref("a"), true)
    await model.hide(ref("a"))
    await model.rename(ref("a"), to: "Harbour")
    await model.fork(ref("a"))
    await model.delete(ref("a"))
    XCTAssertEqual(
      host.params(Methods.HermesSessionsUpdate.self).map(\.connection)
        + host.params(Methods.HermesRenameSession.self).map(\.connection)
        + host.params(Methods.HermesForkSession.self).map(\.connection)
        + host.params(Methods.HermesDeleteSession.self).map(\.connection),
      Array(repeating: "run1:2", count: 6))
  }

  /// Schedules ask on their own timer; once they can be read, the
  /// conversations are read again too.
  func testConversationsAreReadAgainOnceTheSchedulesCanBe() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "first"))
    host.fail(Methods.HermesJobs.self, .connectionFailed)
    host.fail(Methods.HermesSessions.self, .connectionFailed)
    let model = HermesSessionsModel(client: host, wait: { [clock] in await clock!.wait($0) })
    model.onScreen = true
    await model.settled()
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 1, "the schedules failed again")

    host.answer(Methods.HermesJobs.self, HermesJobs())
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    clock.advance()
    await settle()
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 2)
    XCTAssertEqual(ids(model).last, "session:a")
  }

  /// A pull is over only once the conversations were read again too, after
  /// the schedules it read have recovered: a search says nothing of a failure
  /// that is no more.
  func testAPullWaitsForWhatIsReadAgainMeanwhile() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "first"))
    host.fail(Methods.HermesJobs.self, .connectionFailed)
    host.answer(
      Methods.HermesSessionsSearch.self, HermesSessionSearchResults(hits: [hit("a")], offered: true))
    let model = await opened("a")
    model.search("seed")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.searchState, .results)

    host.fail(Methods.HermesSessions.self, .connectionFailed)
    host.hold(Methods.HermesJobs.self)
    host.answer(Methods.HermesJobs.self, HermesJobs())
    let pull = Task { await model.refresh() }
    let held = await host.untilHeld(Methods.HermesJobs.self)
    XCTAssertTrue(held)
    await settle()
    XCTAssertEqual(model.loadError, .connectionFailed)
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    host.hold(Methods.HermesSessions.self)
    host.unhold(Methods.HermesJobs.self)
    host.release(Methods.HermesJobs.self)
    let readAgain = await host.untilHeld(Methods.HermesSessions.self)
    XCTAssertTrue(readAgain)
    await settle()
    XCTAssertNil(model.failure, "said before the read again has ended")
    host.unhold(Methods.HermesSessions.self)
    host.release(Methods.HermesSessions.self)
    await pull.value
    XCTAssertNil(model.loadError)
    XCTAssertNil(model.failure)
  }

  /// A read on its way is not doubled, and none follows it once the history
  /// has gone.
  func testAReadOnItsWayIsTheOnlyOne() async {
    let model = await opened("a")
    host.fail(Methods.HermesSessions.self, .connectionFailed)
    await model.refresh()
    let before = host.count(Methods.HermesSessions.self)
    model.onScreen = false
    host.hold(Methods.HermesSessions.self)
    model.onScreen = true
    let held = await host.untilHeld(Methods.HermesSessions.self)
    XCTAssertTrue(held)
    model.onScreen = false
    model.onScreen = true
    model.onScreen = false
    host.unhold(Methods.HermesSessions.self)
    host.release(Methods.HermesSessions.self)
    await model.settled()
    XCTAssertEqual(host.count(Methods.HermesSessions.self), before + 1)
  }

  func testTheListLoadsAnewForTheNewConnection() async {
    let model = await opened("a")
    XCTAssertEqual(ids(model), ["header:conversations", "session:a"])
    host.hold(Methods.HermesSessions.self)
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("x")]))

    model.connectionChanged()
    await settle()
    XCTAssertEqual(model.content, .loading, "the last connection's rows are not this one's")
    XCTAssertEqual(ids(model), [])
    XCTAssertEqual(host.count(Methods.HermesSessions.self), 2)

    host.release(Methods.HermesSessions.self)
    await model.settled()
    XCTAssertEqual(model.content, .rows)
    XCTAssertEqual(ids(model), ["header:conversations", "session:x"])
  }

  /// The schedules are the connection's too: read again with the list, not
  /// left saying what the last connection had until a pull.
  func testTheSchedulesAreReadAgainForTheNewConnection() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "first"))
    host.answer(
      Methods.HermesJobs.self,
      HermesJobs(jobs: [HermesJobDto(id: "a", name: "Tide report", enabled: true)]))
    let model = await opened("a")
    guard case .scheduledAgents(let before)? = model.row("scheduledAgents") else {
      return XCTFail("no Scheduled Agents row")
    }
    XCTAssertEqual(before, HermesSchedulesSummary(kind: .active, active: 1, total: 1))

    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "second"))
    host.hold(Methods.HermesStatus.self)
    host.answer(Methods.HermesJobs.self, HermesJobs())
    model.connectionChanged()
    await settle()
    // The new connection's sessions are in, its schedules not yet.
    guard case .scheduledAgents(let during)? = model.row("scheduledAgents") else {
      return XCTFail("no Scheduled Agents row")
    }
    XCTAssertEqual(during.kind, .loading, "not the last connection's count")
    host.release(Methods.HermesStatus.self)
    await model.settled()
    await settle()

    guard case .scheduledAgents(let after)? = model.row("scheduledAgents") else {
      return XCTFail("no Scheduled Agents row")
    }
    XCTAssertEqual(after.kind, HermesSchedulesSummary.Kind.none)
  }

  func testSchedulesAndBotsReadBeforeTheSwitchAreNotShown() async {
    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "first"))
    host.answer(
      Methods.HermesJobs.self,
      HermesJobs(jobs: [HermesJobDto(id: "a", name: "Tide report", enabled: true)]))
    host.hold(Methods.HermesJobs.self)
    host.answer(Methods.HermesBotsList.self, roster("a", connection: "first"))
    host.hold(Methods.HermesBotsList.self)
    host.answer(Methods.HermesRoomsList.self, rooms("r1", connection: "first"))
    host.hold(Methods.HermesRoomsList.self)
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("a")]))
    let model = HermesSessionsModel(client: host, wait: { [clock] in await clock!.wait($0) })
    model.onScreen = true
    await settle()

    host.answer(Methods.HermesStatus.self, status(jobs: true, connection: "second"))
    host.hold(Methods.HermesStatus.self)
    host.answer(Methods.HermesBotsList.self, roster("x", connection: "second"))
    host.answer(Methods.HermesRoomsList.self, rooms("r9", connection: "second"))
    model.connectionChanged()
    await settle()
    // The first connection's jobs, bots and rooms land after the switch.
    host.release(Methods.HermesJobs.self)
    host.release(Methods.HermesBotsList.self)
    host.release(Methods.HermesRoomsList.self)
    await settle()
    XCTAssertNil(model.row("room:r1"), "the last connection's room")
    guard case .scheduledAgents(let shown)? = model.row("scheduledAgents") else {
      return XCTFail("no Scheduled Agents row")
    }
    XCTAssertEqual(shown.kind, .loading)
    XCTAssertNil(model.row("bot:a"), "the last connection's bot")
    host.release(Methods.HermesBotsList.self)
    host.release(Methods.HermesRoomsList.self)
    await settle()
    XCTAssertNotNil(model.row("bot:x"))
    XCTAssertNotNil(model.row("room:r9"))

    host.answer(Methods.HermesJobs.self, HermesJobs())
    host.release(Methods.HermesStatus.self)
    await model.settled()
  }

  /// While a switch is on its way the rows are the last connection's, and
  /// an action on one would reach the new connection.
  func testASwitchOnItsWayDropsTheRowsAndReadsNothingUntilItSettles() async {
    host.answer(Methods.HermesBotsList.self, roster("a", connection: "first"))
    host.answer(
      Methods.HermesBotsAvatar.self,
      HermesBotAvatar(name: "a", image: HermesSessionsModelTests.picture))
    host.answer(Methods.HermesRoomsList.self, rooms("r1", connection: "first"))
    let model = await opened("a")
    XCTAssertNotNil(model.picture("a"))
    XCTAssertNotNil(model.row("room:r1"))
    // A bot opening as the switch begins.
    var answer: CheckedContinuation<DrawerHandOffOutcome, Never>?
    model.handOff = { _ in await withCheckedContinuation { answer = $0 } }
    let opening = Task { await model.openBot("a") }
    await settle()
    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("x")]))
    host.answer(Methods.HermesBotsList.self, roster("a", connection: "second"))
    host.answer(Methods.HermesRoomsList.self, rooms("r2", connection: "second"))
    let asked = host.calls.count

    model.connectionSwitching()
    await settle()
    XCTAssertEqual(model.content, .loading)
    XCTAssertEqual(ids(model), [])
    XCTAssertNil(model.picture("a"), "the last connection's picture")

    // What Hermes announces as it switches reads nothing either, and the
    // rooms it announces are not shown; a pull or a reconnect reads nothing.
    host.send(.hermesChanged(HermesChanged(connection: "second")), named: "hermes.changed")
    host.send(
      .hermesRoomsListChanged(rooms("r2", connection: "second")), named: "hermes.rooms.listChanged")
    host.emit(.connected(ChatListModelTests.handshake))
    await model.refresh()
    await settle()
    XCTAssertEqual(
      host.calls.dropFirst(asked).map(\.method).filter { $0 != "hermes.sessions" }, [],
      "nothing is read while it switches")
    XCTAssertEqual(ids(model), [])
    XCTAssertEqual(host.count(Methods.HermesRoomsUnlist.self), 0, "still followed, for after")

    host.hold(Methods.HermesBotsList.self)
    model.connectionChanged()
    await settle()
    XCTAssertEqual(
      ids(model), ["header:rooms", "room:r2", "header:conversations", "session:x"],
      "no bot of the last connection's")
    host.release(Methods.HermesBotsList.self)
    await model.settled()
    XCTAssertEqual(
      ids(model),
      ["header:bots", "bot:a", "header:rooms", "room:r2", "header:conversations", "session:x"])
    guard case .bot(let line)? = model.row("bot:a") else { return XCTFail("no bot row") }
    XCTAssertFalse(line.opening, "the open from before the switch")
    XCTAssertEqual(
      host.params(Methods.HermesBotsAvatar.self).map(\.connection), ["first", "second"])
    answer?.resume(returning: .cancelled)
    _ = await opening.value
  }

  func testReadsQueuedBeforeAPickAreNotSentWhileItSwitches() async {
    let model = await opened("a")
    host.hold(Methods.HermesSessions.self)
    host.hold(Methods.HermesStatus.self)
    host.hold(Methods.HermesRoomsList.self)
    // A read of each on its way, and another of each queued behind it.
    host.send(.hermesChanged(HermesChanged(connection: "other")), named: "hermes.changed")
    await settle()
    host.send(.hermesChanged(HermesChanged(connection: "other")), named: "hermes.changed")
    await settle()
    let asked = host.calls.count

    model.connectionSwitching()
    host.release(Methods.HermesSessions.self)
    host.release(Methods.HermesStatus.self)
    host.release(Methods.HermesRoomsList.self)
    await settle()
    XCTAssertEqual(host.calls.count, asked, "the queued reads wait for the switch to end")
    XCTAssertEqual(ids(model), [], "the last connection's rows do not come back")
    XCTAssertEqual(model.content, .loading)

    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("x")]))
    model.connectionChanged()
    await model.settled()
    XCTAssertEqual(ids(model), ["header:conversations", "session:x"])
  }

  func testASearchShowingIsAskedAgainWithoutTheLastConnectionsHits() async {
    let model = await opened("a")
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(
        hits: [hit("a")],
        offered: true))
    model.search("seed")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(ids(model), ["hit:a"])

    host.answer(Methods.HermesSessions.self, HermesSessions(sessions: [session("x")]))
    host.answer(
      Methods.HermesSessionsSearch.self,
      HermesSessionSearchResults(
        hits: [hit("x")],
        offered: true))
    model.connectionChanged()
    await settle()
    XCTAssertEqual(model.searchState, .searching)
    XCTAssertEqual(ids(model), ["search:status"], "no hit of the last connection's")

    clock.advance()
    await settle()
    XCTAssertEqual(host.count(Methods.HermesSessionsSearch.self), 2)
    XCTAssertEqual(ids(model), ["hit:x"])
  }
}
