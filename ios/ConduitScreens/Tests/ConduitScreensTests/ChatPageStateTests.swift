import ConduitProtocol
import ConduitStrings
import CoreText
import XCTest

@testable import ConduitScreens

final class ChatPageStateTests: XCTestCase {
  private let english = ConduitStrings(languageTag: "en", preferredLanguages: [])

  func testACoreStatusLineIsSaidInTheAppsLanguage() {
    let words = TranscriptWords(ConduitStrings(languageTag: "de", preferredLanguages: []))
    let lines = [
      MessageStatusDto(description: "As sent", phrase: .sourcesRetrieved, count: 4),
      MessageStatusDto(description: "Reading the chart"),
    ]
    let block = MessageBlockDto(kind: .status, statuses: lines)
    XCTAssertEqual(words.title(block), "Reading the chart")
    XCTAssertEqual(
      words.body(block),
      """
      4 Quellen abgerufen
      Reading the chart
      """)
  }

  func testTheBarNamesTheChatANewChatOrAnUntitledOne() {
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(chatId: "chat-ebb", title: " Tide tables "), strings: english)
        .title,
      "Tide tables")
    XCTAssertEqual(ChatPageContent(ChatPageFacts(), strings: english).title, english.newChat)
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(chatId: "chat-ebb", title: "  "), strings: english).title,
      english.untitled)
  }

  func testTheModelShowsWhereFlutterShowsItsPill() {
    let shown = ChatPageContent(ChatPageFacts(model: "Gull 4"), strings: english)
    XCTAssertEqual(shown.model, "Gull 4")
    XCTAssertEqual(shown.modelAccessibilityLabel, "\(english.chooseModel): Gull 4")
    // A Hermes bot's chat, or a single-agent Hermes-only setup.
    let hidden = ChatPageContent(
      ChatPageFacts(model: "Kestrel", showsModel: false), strings: english)
    XCTAssertNil(hidden.model)
    XCTAssertNil(hidden.modelAccessibilityLabel)
  }

  func testTheStatusSaysWhatAppliesInOneOrder() {
    XCTAssertNil(ChatPageContent(ChatPageFacts(), strings: english).status)
    let all = ChatPageContent(
      ChatPageFacts(readOnly: true, temporary: true, hermes: true, answering: true),
      strings: english)
    XCTAssertEqual(
      all.status,
      [english.temporaryChat, english.readOnly, english.sidebarHermesTab,
        english.chatComparisonSlotResponding].joined(separator: " · "))
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(answering: true), strings: english).status,
      english.chatComparisonSlotResponding)
  }

  /// An answer waiting in the outbox: the app still counts it as streaming,
  /// so the message box sends nothing beside it, before the core's state
  /// comes and after. Nothing is being written, so the bar says no
  /// "Responding" and the box offers no Stop.
  func testAnAnswerWaitingToGoOutKeepsTheBoxBusyWithNothingToStop() {
    let facts = ChatPageFacts(answering: true, responding: false)
    XCTAssertNil(ChatPageContent(facts, strings: english).status)
    let state = QueueState(chatId: "c1", offer: true, answering: true, stop: false)
    for queue in [nil, state] {
      for text in ["", "Tides?"] {
        let actions = ComposerRules.busyActions(queue, page: facts, refused: false, text: text)
        XCTAssertEqual(
          ComposerRules.face(actions),
          ComposerFace(disc: queue != nil && !text.isEmpty ? .queue(enabled: true) : .send(enabled: false)))
      }
    }
    // The two come apart: the core's state may be the one from before.
    let before = QueueState(chatId: "c1", offer: true, answering: true, stop: true)
    XCTAssertFalse(ComposerRules.busyActions(before, page: facts, refused: false, text: "").stop)
    // A reply the page does not know of, such as a Hermes turn picked up
    // again, is the core's to say.
    XCTAssertTrue(ComposerRules.busyActions(before, page: ChatPageFacts(), refused: false, text: "").stop)
    // Refused as busy, a reply the app does not show is running: Stop.
    let refused = ComposerRules.busyActions(nil, page: facts, refused: true, text: "")
    XCTAssertEqual(ComposerRules.face(refused).disc, .stop)
  }

  func testThePageKnowsItsDirectionAndShade() {
    let content = ChatPageContent(
      ChatPageFacts(rightToLeft: true, pageColor: 0xFF10_1418), strings: english)
    XCTAssertTrue(content.rightToLeft)
    XCTAssertTrue(content.dark)
    XCTAssertFalse(ChatPageContent(ChatPageFacts(), strings: english).dark)
  }
}

final class ChatPagePanGateTests: XCTestCase {
  private func opens(
    _ x: Double, _ y: Double = 0, rightToLeft: Bool = false, inTextField: Bool = false,
    scrollers: [ChatPagePanGate.Scroller] = []
  ) -> Bool {
    ChatPagePanGate.opensDrawer(
      velocityX: x, velocityY: y, rightToLeft: rightToLeft, inTextField: inTextField,
      scrollers: scrollers)
  }

  func testASidewaysDragTowardOpenOpensTheDrawer() {
    XCTAssertTrue(opens(400))
    XCTAssertTrue(opens(-400, rightToLeft: true))
    // Away from open, or upright: the page keeps it.
    XCTAssertFalse(opens(-400))
    XCTAssertFalse(opens(400, rightToLeft: true))
    XCTAssertFalse(opens(200, 300))
    XCTAssertFalse(opens(0, 0))
  }

  func testAFieldKeepsItsDrags() {
    XCTAssertFalse(opens(400, inTextField: true))
  }

  /// A code block or a table that scrolls sideways (none in the placeholder
  /// page yet): it scrolls while it can, and the drawer opens from its end.
  func testAScrollerUnderTheFingerWinsWhileItCanStillScrollThatWay() {
    let midway = ChatPagePanGate.Scroller(fingerRight: 120, fingerLeft: 80)
    XCTAssertFalse(opens(400, scrollers: [midway]))
    let atItsStart = ChatPagePanGate.Scroller(fingerRight: 0, fingerLeft: 200)
    XCTAssertTrue(opens(400, scrollers: [atItsStart]))
    // Nested: any one that can still scroll keeps it.
    XCTAssertFalse(opens(400, scrollers: [atItsStart, midway]))
    // Right to left the drawer opens with the finger moving left.
    let atItsEnd = ChatPagePanGate.Scroller(fingerRight: 200, fingerLeft: 0.2)
    XCTAssertTrue(opens(-400, rightToLeft: true, scrollers: [atItsEnd]))
    XCTAssertFalse(opens(-400, rightToLeft: true, scrollers: [midway]))
  }

  func testTheJumpButtonShowsPastFortyEightAndHidesUnderTwelve() {
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 0, showing: false))
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 30, showing: false), "not yet")
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 49, showing: false))
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 30, showing: true), "stays between")
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 12, showing: true))
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 11, showing: true))
  }

  func testAFailureBeforeTheTranscriptShowsSaysSoAndOneAfterStaysSilent() {
    func overlay(_ status: TranscriptModel.Status, rows: Bool, landed: Bool) -> TranscriptOverlay {
      TranscriptOverlay.choose(status: status, hasRows: rows, landed: landed)
    }
    // Live rows came, then the first read failed: the list never showed.
    XCTAssertEqual(overlay(.failed(.internal), rows: true, landed: false), .failed)
    XCTAssertEqual(overlay(.failed(.internal), rows: false, landed: false), .failed)
    XCTAssertEqual(overlay(.failed(.internal), rows: true, landed: true), .none, "a refresh of what shows")
    XCTAssertEqual(overlay(.loading, rows: true, landed: false), .loading, "rows not shown yet")
    XCTAssertEqual(overlay(.loading, rows: true, landed: true), .none)
    XCTAssertEqual(overlay(.loading, rows: false, landed: false), .loading)
    XCTAssertEqual(overlay(.ready, rows: false, landed: false), .newChat)
    XCTAssertEqual(overlay(.ready, rows: true, landed: false), .none)
    XCTAssertEqual(overlay(.newChat, rows: false, landed: false), .newChat)
    XCTAssertEqual(overlay(.newChat, rows: true, landed: false), .none, "its first question, sent from here")
    // Its newest page holds nothing drawn, older pages remain: "Show
    // earlier" is the content.
    XCTAssertEqual(
      TranscriptOverlay.choose(status: .ready, hasRows: false, landed: false, olderRemain: true), .none)
  }

}

/// The native page's composer: the send table's rules, the draft it shares
/// with Flutter's composer, and Regenerate by the core's footer rule.
final class ChatComposerRulesTests: XCTestCase {

  /// The core's shared cases for what the message box offers while an
  /// answer runs (`packages/conduit_core/test/fixtures/chat_page/busy_composer.json`),
  /// the file the core's own test reads.
  func testTheBusyRulesSharedCases() throws {
    let cases = try ChatPageMenuFixtureTests.cases("busy_composer")
    XCTAssertGreaterThan(cases.count, 10, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      let given = testCase["facts"] as? [String: Any] ?? [:]
      let inputs = testCase["inputs"] as? [String: Any] ?? [:]
      let expected = try XCTUnwrap(testCase["expected"] as? [String: Any], name)
      func flag(_ map: [String: Any], _ key: String) -> Bool { map[key] as? Bool ?? false }
      let facts = BusyFacts(
        answering: flag(given, "answering"), stop: flag(given, "stop"), queue: flag(given, "queue"),
        hermes: QueueHermes(rawValue: given["hermes"] as? String ?? "none"))
      let actions = ComposerRules.busyActions(
        facts, typed: flag(inputs, "typed"), files: flag(inputs, "files"),
        uploading: flag(inputs, "uploading"), sendingDraft: flag(inputs, "sendingDraft"),
        voiceCall: flag(inputs, "voiceCall"), ownModels: flag(inputs, "ownModels"))
      XCTAssertEqual(
        actions,
        BusyActions(
          stop: flag(expected, "stop"), queue: flag(expected, "queue"), steer: flag(expected, "steer"),
          returnKey: try XCTUnwrap(BusyReturn(rawValue: expected["returnKey"] as? String ?? ""), name),
          voiceCall: flag(expected, "voiceCall")),
        name)
    }
  }

  private let idle = BusyFacts()
  private let openWebUi = BusyFacts(answering: true, stop: true, queue: true)
  private let hermes = BusyFacts(answering: true, stop: true, hermes: .steer)
  private let held = BusyFacts(answering: true, stop: true)

  /// The round button does what Return does; Stop moves aside while words
  /// are typed, and Steer takes plus's place.
  func testTheFaceFollowsTheBusyRule() {
    func face(_ facts: BusyFacts, _ text: String, callOut: Bool = false) -> ComposerFace {
      ComposerRules.face(ComposerRules.busyActions(facts, text: text, tray: []), callOut: callOut)
    }
    XCTAssertEqual(face(idle, "  "), ComposerFace(disc: .send(enabled: false)))
    XCTAssertEqual(face(idle, "Tides?"), ComposerFace(disc: .send(enabled: true)))
    XCTAssertEqual(face(openWebUi, " \n"), ComposerFace(disc: .stop))
    XCTAssertEqual(face(openWebUi, "Tides?"), ComposerFace(disc: .queue(enabled: true), stopAside: true))
    XCTAssertEqual(
      face(hermes, "Tides?"), ComposerFace(disc: .sendNext(enabled: true), stopAside: true, steer: true))
    XCTAssertEqual(
      face(BusyFacts(answering: true, stop: true, hermes: .nextOnly), "Tides?"),
      ComposerFace(disc: .sendNext(enabled: true), stopAside: true))
    XCTAssertEqual(face(held, "Tides?"), ComposerFace(disc: .stop), "nothing offered: the words wait behind Stop")
    XCTAssertEqual(
      face(BusyFacts(answering: true, queue: true), "Tides?"), ComposerFace(disc: .queue(enabled: true)),
      "another person's reply: no Stop, the words are queued")
    XCTAssertEqual(
      face(BusyFacts(answering: true, queue: true), ""), ComposerFace(disc: .send(enabled: false)),
      "another person's reply with nothing typed")
    XCTAssertEqual(
      face(openWebUi, "", callOut: true), ComposerFace(disc: .stop), "Stop stays while a queue call is out")
    XCTAssertEqual(
      face(openWebUi, "Next", callOut: true), ComposerFace(disc: .queue(enabled: false), stopAside: true))
    XCTAssertEqual(
      face(hermes, "Next", callOut: true),
      ComposerFace(disc: .sendNext(enabled: false), stopAside: true, steer: true, steerEnabled: false))
  }

  /// A tap on the round button and a Return that sends do what the face
  /// says; Return never stops.
  func testTheButtonAndReturnDoWhatTheFaceSays() {
    func both(_ facts: BusyFacts, _ text: String, callOut: Bool = false) -> [ComposerRules.Tap] {
      let actions = ComposerRules.busyActions(facts, text: text, tray: [])
      return [
        ComposerRules.tap(actions, text: text, callOut: callOut),
        ComposerRules.returnTap(actions, text: text, callOut: callOut),
      ]
    }
    XCTAssertEqual(both(idle, "  Tides?\n"), [.send("Tides?"), .send("Tides?")])
    XCTAssertEqual(both(idle, " "), [.none, .none])
    XCTAssertEqual(both(openWebUi, ""), [.stop, .none], "Return does nothing while an answer runs")
    XCTAssertEqual(both(openWebUi, " Next one "), [.queue("Next one"), .queue("Next one")])
    XCTAssertEqual(both(hermes, "Use metric"), [.sendNext("Use metric"), .sendNext("Use metric")])
    XCTAssertEqual(both(held, "Next one"), [.stop, .none])
    XCTAssertEqual(both(openWebUi, "Next one", callOut: true), [.none, .none], "a second press waits for the reply")
    XCTAssertEqual(
      ComposerRules.steerTap(ComposerRules.busyActions(hermes, text: " Use metric", tray: []), text: " Use metric"),
      .steer("Use metric"))
    XCTAssertEqual(
      ComposerRules.steerTap(ComposerRules.busyActions(openWebUi, text: "Use metric", tray: []), text: "Use metric"),
      .none, "Steer only where the gateway takes it")
  }

  /// Idle and empty where a call is offered, the round button is a
  /// waveform that starts one; Return never does.
  func testTheRoundButtonStartsAVoiceCallOnlyWithNothingToSend() {
    func both(_ facts: BusyFacts, _ text: String) -> (ComposerFace.Disc, [ComposerRules.Tap]) {
      let actions = ComposerRules.busyActions(facts, text: text, tray: [], voiceCall: true)
      return (
        ComposerRules.face(actions).disc,
        [ComposerRules.tap(actions, text: text), ComposerRules.returnTap(actions, text: text)]
      )
    }
    XCTAssertEqual(both(idle, " ").0, .voiceCall)
    XCTAssertEqual(both(idle, " ").1, [.voiceCall, .none])
    XCTAssertEqual(both(idle, "Tides?").1, [.send("Tides?"), .send("Tides?")])
    XCTAssertEqual(both(openWebUi, "").0, .stop)
    XCTAssertEqual(
      both(BusyFacts(answering: true, queue: true), "").0, .send(enabled: false),
      "no call while another person's reply runs")
    let file = ChatPageFacts.TrayItem(key: "f", name: "shore.png", status: .completed)
    XCTAssertEqual(
      ComposerRules.face(ComposerRules.busyActions(idle, text: "", tray: [file], voiceCall: true)).disc,
      .send(enabled: true), "files alone send")
  }

  /// The facts the busy rule reads: the core's queue state for the chat
  /// shown, and a reply the page knows of before the core's state says so.
  func testTheFactsAreTheCoresWithThePagesReplyAdded() {
    XCTAssertEqual(BusyFacts(nil, pageAnswering: false), BusyFacts())
    XCTAssertEqual(
      BusyFacts(nil, pageAnswering: true), BusyFacts(answering: true, stop: true),
      "not read yet: Stop, as before the core's state came")
    let other = QueueState(chatId: "c1", offer: true, answering: true, stop: false)
    XCTAssertEqual(
      BusyFacts(other, pageAnswering: true), BusyFacts(answering: true, stop: false, queue: true),
      "the core says whose reply it is")
    let desktop = QueueState(chatId: "c1", answering: true, stop: true, hermes: .steer)
    XCTAssertEqual(BusyFacts(desktop, pageAnswering: false), BusyFacts(answering: true, stop: true, hermes: .steer))
  }

  func testReturnSendsByTheSettingCommandReturnAlwaysShiftReturnNever() {
    XCTAssertTrue(ComposerRules.sends(.command, sendOnEnter: false, composing: false))
    XCTAssertFalse(ComposerRules.sends(.plain, sendOnEnter: false, composing: false))
    XCTAssertTrue(ComposerRules.sends(.plain, sendOnEnter: true, composing: false))
    XCTAssertFalse(ComposerRules.sends(.shift, sendOnEnter: true, composing: false))
  }

  func testDictatedWordsGoOutOnceTheDictationIsOverAndTheFieldHoldsJustThem() {
    func sends(_ dictation: ChatPageFacts.Dictation, field: String, editing: Bool = false) -> Bool? {
      ComposerRules.sendsDictated("Low tide?", dictation: dictation, field: field, editing: editing)
    }
    XCTAssertEqual(sends(.idle, field: "Low tide?"), true)
    for running in [ChatPageFacts.Dictation.starting, .listening, .transcribing] {
      XCTAssertNil(sends(running, field: "Low tide?"), "they wait")
    }
    XCTAssertEqual(sends(.idle, field: ""), false, "another chat's field")
    XCTAssertEqual(sends(.idle, field: "Low tide? And high?"), false)
    XCTAssertEqual(sends(.idle, field: "Low tide?", editing: true), false)
  }

  func testReturnConfirmsMarkedTextAndNeverSendsWhileComposing() {
    for key in [ComposerRules.Key.plain, .shift, .command] {
      XCTAssertFalse(ComposerRules.sends(key, sendOnEnter: true, composing: true))
    }
    XCTAssertFalse(ComposerRules.takesReturn(sendOnEnter: true, composing: true), "the input method has it")
    XCTAssertTrue(ComposerRules.takesReturn(sendOnEnter: true, composing: false))
    XCTAssertFalse(ComposerRules.takesReturn(sendOnEnter: false, composing: false))
  }

  func testThePinCorrectsUntilTheQuestionIsMeasuredAtTheTop() {
    // Laid out from estimates: go where it is thought to be, and look again.
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 900, measured: false, offset: 0, listTop: 100, maxOffset: 2_000),
      .init(offset: 800, done: false))
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 900, measured: false, offset: 800, listTop: 100, maxOffset: 2_000),
      .init(offset: nil, done: false), "there by estimate, not yet measured")
    // Measured somewhere else once the rows above it were drawn.
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 1_140, measured: true, offset: 800, listTop: 100, maxOffset: 2_000),
      .init(offset: 1_040, done: false))
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 1_140, measured: true, offset: 1_040, listTop: 100, maxOffset: 2_000),
      .init(offset: nil, done: true))
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 1_140, measured: true, offset: 300, listTop: 100, maxOffset: 500),
      .init(offset: 500, done: false), "no further than the end can go")
    XCTAssertEqual(
      PinnedTurn.correction(questionTop: 1_140, measured: true, offset: 500, listTop: 100, maxOffset: 500),
      .init(offset: nil, done: true), "at the end, as far as it goes")
  }

  func testARefusalSaysWhy() {
    func reason(_ code: ErrorCode, _ args: [String: String] = [:]) -> NotSent {
      NotSent(RpcError(code: code, args: args))
    }
    XCTAssertEqual(reason(.conflict, ["reason": "composerHolds"]), .composerHolds)
    XCTAssertEqual(reason(.conflict, ["reason": "closed"]), .chatClosed)
    XCTAssertEqual(reason(.conflict, ["reason": "generating"]), .replyRunning)
    XCTAssertEqual(reason(.conflict, ["reason": "stopped"]), .stopped)
    XCTAssertEqual(
      reason(.conflict), .failed, "a conflict that does not say a reply runs never claims one does")
    XCTAssertEqual(reason(.conflict, ["reason": "saving"]), .failed)
    XCTAssertEqual(reason(.conflict, ["reason": "deleting"]), .failed)
    XCTAssertEqual(
      reason(.sessionExpired, ["reason": "closed"]), .chatClosed, "the app left the chat while it waited")
    XCTAssertEqual(reason(.daemonUnavailable), .failed)
    XCTAssertEqual(
      reason(.unsupported, ["reason": "libreChatTemporaryChat"]), .libreChatTemporary,
      "not a missing model")
    XCTAssertEqual(
      reason(.unsupported, ["reason": "temporaryChatNotAllowed"]), .temporaryNotAllowed)
    XCTAssertEqual(reason(.unsupported, ["reason": "temporaryChatCannotGoOn"]), .temporaryChatCannotGoOn)
    XCTAssertEqual(reason(.unsupported), .noModels)
    XCTAssertEqual(reason(.unsupported, ["reason": "aLaterReason"]), .failed, "not a missing model")
    XCTAssertEqual(reason(.unauthenticated), .notReady)
    XCTAssertEqual(reason(.notFound), .notReady)
    XCTAssertEqual(reason(.serverError), .failed)
    XCTAssertEqual(reason(.serverError, ["reason": "settingsUnread"]), .settingsUnread)
    XCTAssertEqual(NotSent(CancellationError()), .failed)
    XCTAssertEqual(
      reason(.tailscaleNotConnected, ["routing": "always", "reason": "notInBuild"]), .always(.notInBuild))
    XCTAssertEqual(reason(.tailscaleNotConnected, ["reason": "off"]), .failed, "not set to Always")
  }

  /// A send, an edit, Regenerate and a queued message say the same of it, with
  /// the args as the services' `backendRefusal` makes them.
  func testABackendThatTakesNoTurnIsSaidInTheAppsWords() {
    let polish = ConduitStrings(languageTag: "pl", preferredLanguages: [])
    let words = TranscriptWords(polish)
    let signIn = { (backend: String) in polish.chatBackendSignInRequired(backend: backend) }
    let cases: [(BackendRefusal, ErrorCode, [String: String], said: String, standardPage: Bool)] = [
      (.openWebUiSignedOut, .unauthenticated, ["backend": "openWebUi", "reason": "openWebUiSignedOut"],
        signIn("Open WebUI"), true),
      (.libreChatSignedOut, .unauthenticated, ["backend": "libreChat", "reason": "libreChatSignedOut"],
        signIn("LibreChat"), true),
      (.hermesAwaitsSignIn, .unauthenticated, ["backend": "hermes", "reason": "hermesAwaitsSignIn"],
        signIn("Hermes"), true),
      (.hermesNotConfigured, .unauthenticated, ["backend": "hermes", "reason": "hermesNotConfigured"],
        polish.chatBackendHermesNotSetUp, true),
      (.hermesTurnedOff, .unauthenticated, ["backend": "hermes", "reason": "hermesTurnedOff"],
        polish.chatBackendHermesTurnedOff, true),
      (.directChatOtherModel, .unsupported, ["reason": "directChatOtherModel"],
        polish.chatStaysOnDeviceNeedsDirectModel, false),
      (.modelCannotAnswer, .unsupported, ["reason": "modelCannotAnswer"], polish.chatModelCannotAnswer, false),
      (.modelsUnread, .serverError, ["reason": "modelsUnread"], polish.unableToLoadModels, false),
      (.modelGone, .notFound, ["model": "retired"], polish.chatBackendModelUnavailable, false),
    ]
    XCTAssertEqual(cases.map(\.0), BackendRefusal.allCases)
    for (refusal, code, args, said, standardPage) in cases {
      let reason = NotSent(RpcError(code: code, args: args))
      XCTAssertEqual(reason, .backend(refusal))
      XCTAssertEqual(words.notSent(reason), "\(polish.nativeChatPageNotSent) · \(said)")
      XCTAssertEqual(words.refusal(reason), said, "Regenerate")
      XCTAssertEqual(words.editRefusal(reason), said)
      XCTAssertEqual(words.queueRefusal(args: args, text: "Sent as text"), said)
      XCTAssertEqual(reason.opensStandardPage, standardPage, "\(refusal)")
      XCTAssertTrue(SendRecovery.putsTextBack(reason, sameConversation: true))
    }
    // A comparison's `modelUnavailable` names its `models`: another refusal.
    let compared = NotSent(
      RpcError(code: .invalidParams, args: ["reason": "modelUnavailable", "models": "[\"retired\"]"]))
    XCTAssertEqual(compared, .comparison(reason: "modelUnavailable", models: ["retired"], source: nil))
    XCTAssertEqual(words.refusal(compared), polish.chatCompareErrorModelUnavailable(models: "retired", count: 1))
  }

  /// The core's shared cases for why a backend takes no turn
  /// (`packages/conduit_core/test/fixtures/transcript/backend_refusals.json`),
  /// which the services' own test holds to every reason the core has.
  func testEveryReasonOfTheCoreIsKnownAndLoggedByItsName() throws {
    var known: [BackendRefusal] = []
    var always: [AlwaysRefusal] = []
    for testCase in try TranscriptRulesTests.fixture("backend_refusals") {
      let name = try XCTUnwrap(testCase["name"] as? String)
      let args = try XCTUnwrap(testCase["args"] as? [String: String], name)
      if let refusal = AlwaysRefusal(args: args) {
        always.append(refusal)
      } else {
        known.append(try XCTUnwrap(BackendRefusal(args: args), name))
      }
      let line = RefusalLog.line("send", RpcError(code: .unsupported, args: args), answering: false)
      let logged = args["reason"] ?? "none"
      XCTAssertTrue(line.contains(" reason=\(logged) "), "\(name): \(line)")
    }
    XCTAssertEqual(Set(known), Set(BackendRefusal.allCases))
    XCTAssertEqual(known.count, BackendRefusal.allCases.count)
    XCTAssertEqual(Set(always), Set(AlwaysRefusal.allCases))
    XCTAssertEqual(always.count, AlwaysRefusal.allCases.count)
  }

  func testAnAlwaysRefusalIsSaidInItsOwnWords() {
    let english = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let words = TranscriptWords(english)
    let reason = NotSent(RpcError(code: .tailscaleNotConnected, args: ["routing": "always", "reason": "off"]))
    XCTAssertEqual(words.refusal(reason), english.tailscaleAlwaysNotConnected)
    XCTAssertEqual(words.notSent(reason), "\(english.nativeChatPageNotSent) · \(english.tailscaleAlwaysNotConnected)")
    XCTAssertEqual(words.editRefusal(reason), english.tailscaleAlwaysNotConnected)
    XCTAssertTrue(SendRecovery.putsTextBack(reason, sameConversation: true), "the text stays, to send again")
    XCTAssertEqual(
      words.queueRefusal(args: ["routing": "always", "reason": "off"], text: "Sent as text"),
      english.tailscaleAlwaysNotConnected)
  }

  func testATrayRefusalSaysWhatChanged() {
    func reason(_ code: ErrorCode, _ args: [String: String] = [:]) -> NotSent {
      NotSent(RpcError(code: code, args: args))
    }
    XCTAssertEqual(reason(.conflict, ["reason": "trayChanged"]), .trayChanged)
    XCTAssertEqual(reason(.conflict, ["reason": "trayNotReady"]), .trayNotReady)
    XCTAssertEqual(
      reason(.conflict, ["reason": "hermesFiles", "refusal": "notItsOwnChat"]), .hermesFiles(notAHermesModel: false))
    XCTAssertEqual(
      reason(.conflict, ["reason": "hermesFiles", "refusal": "notAHermesModel"]), .hermesFiles(notAHermesModel: true))
    XCTAssertEqual(reason(.unsupported, ["reason": "contextNotOffered"]), .contextNotOffered, "not a missing model")
    for refused in [NotSent.trayChanged, .trayNotReady, .hermesFiles(notAHermesModel: false), .contextNotOffered] {
      XCTAssertTrue(SendRecovery.putsTextBack(refused, sameConversation: true), "the text and the tray stay")
    }
  }

  /// The core's shared cases, as `turns.send` carries a refusal.
  func testARefusedFileIsSaidInTheAppsWords() throws {
    let english = ConduitStrings(languageTag: "en", preferredLanguages: [])
    func said(_ args: [String: String]) -> String {
      TranscriptWords(english).refusal(
        NotSent(RpcError(code: .invalidParams, args: args.merging(["reason": "fileRefused"]) { $1 })))
    }
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("file_refusals.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertFalse(cases.isEmpty)
    for testCase in cases {
      var args = ["refusal": testCase["reason"] as! String]
      args["name"] = testCase["file"] as? String
      args["limit"] = (testCase["limit"] as? Int).map(String.init)
      XCTAssertEqual(said(args), testCase["expected"] as! String, testCase["name"] as! String)
    }
    XCTAssertEqual(said(["refusal": "aLaterReason"]), english.errorMessage)
    let words = TranscriptWords(english)
    // An answer's error names the reason alone.
    XCTAssertEqual(
      words.error(MessageBlockDto(kind: .error, error: "As stored", type: "tooMuchText")),
      english.fileRefusalTooMuchText)
    XCTAssertEqual(
      words.error(MessageBlockDto(kind: .error, error: "As stored", type: "tooMuchChatPdfText")),
      english.fileRefusalTooMuchChatPdfText)
    XCTAssertEqual(words.error(MessageBlockDto(kind: .error, error: "As stored", type: "aLaterReason")), "As stored")
  }

  func testTheFieldNeverAsksLessThanThePillAndScrollsPastFiveLines() {
    // The body text at the default size: a 20.3 pt line and 8 + 8 insets.
    let one = ComposerLayout.fieldHeight(fits: 37, lineHeight: 20.3, insets: 16, maxLines: 5)
    XCTAssertEqual(one.height, ComposerLayout.pillHeight - 2 * ComposerLayout.fieldGap)
    XCTAssertFalse(one.scrolls)
    let many = ComposerLayout.fieldHeight(fits: 300, lineHeight: 20.3, insets: 16, maxLines: 5)
    XCTAssertEqual(many.height, 118)
    XCTAssertTrue(many.scrolls)
    let large = ComposerLayout.fieldHeight(fits: 50, lineHeight: 34, insets: 16, maxLines: 5)
    XCTAssertEqual(large.height, 50, "a larger line sets its own floor")
  }

  func testARefusedSendsTextGoesBackOnlyToTheConversationItWasTypedIn() {
    XCTAssertTrue(SendRecovery.putsTextBack(.failed, sameConversation: true))
    XCTAssertTrue(SendRecovery.putsTextBack(.noModels, sameConversation: true))
    XCTAssertFalse(
      SendRecovery.putsTextBack(.failed, sameConversation: false),
      "another chat shows now: its field is not this text's")
    XCTAssertFalse(SendRecovery.putsTextBack(.chatClosed, sameConversation: true))
    XCTAssertEqual(
      SendRecovery.textBack(.failed, typed: " Low? ", words: "Low?", sameConversation: true), " Low? ")
    XCTAssertEqual(
      SendRecovery.textBack(.composerHolds, typed: nil, words: "Explain the math", sameConversation: true),
      "Explain the math", "a follow-up refused with no row goes back to the field")
    XCTAssertNil(
      SendRecovery.textBack(.failed, typed: nil, words: "Explain the math", sameConversation: true),
      "a follow-up refused otherwise is the not-sent row's")
    XCTAssertNil(
      SendRecovery.textBack(.composerHolds, typed: nil, words: "Explain the math", sameConversation: false))

    // Given back once its chat was known (here a new chat shown again). The
    // page's facts come before Flutter's composer has bound that chat, which
    // refuses an edit for it until then and tells its draft once bound.
    var held = SendRecovery.HeldText(text: "First words", chatId: nil, conversation: 4)
    func now(
      _ flutterChat: String?, _ flutterDraft: String, _ revision: Int, field: String = "", conversation: Int = 4,
      page: Int? = nil, read: ChatPageFacts.DraftRead = .read
    ) -> SendRecovery.HeldText.Now {
      held.now(
        shownChat: nil, flutterChat: flutterChat, flutterRead: read, flutterDraft: flutterDraft,
        flutterRevision: revision, pageRevision: page ?? held.sentAt ?? revision, conversation: conversation,
        field: field)
    }
    XCTAssertEqual(now("chat-reef", "", 3), .wait, "Flutter's composer still holds the chat shown before")
    XCTAssertEqual(now(nil, "", 3, read: .unknown), .wait, "a cold new chat: its draft is still being read")
    XCTAssertEqual(
      now(nil, "", 3, read: .unread), .wait,
      "its read failed: a stored draft may exist, so the text stays held")
    XCTAssertEqual(
      now(nil, "", 3, field: "Low tide?", read: .unread), .wait,
      "the field is the person's own meanwhile; the text waits for a read that succeeds")
    XCTAssertEqual(now(nil, "", 3), .put("First words"), "bound to the new chat")
    held.sentAt = 4
    XCTAssertEqual(now(nil, "", 3, field: "First words"), .wait, "the edit's answer is not back")
    XCTAssertEqual(
      now("chat-reef", "", 4, field: "First words"), .wait, "refused: the composer moved; tried again once bound")
    XCTAssertEqual(now(nil, "", 4), .put("First words"), "bound again, the field emptied by its draft")
    held.sentAt = 5
    XCTAssertEqual(now(nil, "First words", 5, field: "First words"), .taken, "in Flutter's draft: done")
    XCTAssertEqual(now(nil, "", 3, field: "Low tide?"), .wait, "waits without looking at the field")
    // Put back, then cleared or sent by the person before Flutter answered:
    // their edit is newer than the put, and the text never comes back.
    XCTAssertEqual(now(nil, "", 6, page: 6), .drop, "cleared since it was put: not put again")
    XCTAssertEqual(now(nil, "", 5, page: 6), .drop, "even before Flutter has that edit")
    held.sentAt = nil
    XCTAssertEqual(now(nil, "", 3, field: "Low tide?"), .drop, "never over what was typed since")
    XCTAssertEqual(now(nil, "", 3, conversation: 5), .drop, "another conversation shows by now")
    XCTAssertEqual(
      now(nil, "Saved notes", 3), .drop,
      "the chat's own saved draft stays: never written over, even before the field shows it")
  }

  func testTheSharedDraftTakesWhatFlutterHoldsOnlyOnceFlutterHasEveryEditMadeHere() {
    var draft = SharedDraft()
    XCTAssertFalse(draft.show(chat: "chat-tide"))
    XCTAssertEqual(draft.told(draft: "Saved words", chatId: "chat-tide", revision: 0), "Saved words")
    XCTAssertEqual(draft.edit("Saved words a"), 1)
    XCTAssertEqual(draft.edit("Saved words ab"), 2)
    XCTAssertNil(
      draft.told(draft: "Saved words a", chatId: "chat-tide", revision: 1),
      "an echo of an older edit never overwrites newer typing")
    XCTAssertNil(draft.told(draft: "Saved words ab", chatId: "chat-tide", revision: 2), "the same text")
    XCTAssertEqual(
      draft.told(draft: "From a share", chatId: "chat-tide", revision: 2), "From a share",
      "changed in Flutter after every edit here")
    XCTAssertNil(draft.told(draft: "Reef draft", chatId: "chat-reef", revision: 2), "another chat's")
    XCTAssertTrue(draft.show(chat: "chat-reef"), "another chat clears what showed")
    XCTAssertEqual(draft.text, "")
    XCTAssertEqual(draft.told(draft: "Reef draft", chatId: "chat-reef", revision: 2), "Reef draft")

    // Named, but its draft not read yet: a cold new chat's id is nil, as is
    // the draft's chat before the composer has told anything.
    var cold = SharedDraft()
    XCTAssertFalse(cold.show(chat: nil))
    XCTAssertNil(cold.told(draft: "", chatId: nil, revision: 0, read: .unknown))
    XCTAssertFalse(cold.composerHolds, "unknown: the field takes no typing")
    XCTAssertNil(cold.told(draft: "", chatId: nil, revision: 0, read: .unread))
    XCTAssertTrue(cold.composerHolds, "its read failed: the field is the person's own")
    XCTAssertNil(cold.told(draft: "", chatId: nil, revision: 0, read: .read))
    XCTAssertTrue(cold.composerHolds)

    // The field takes typing only while Flutter's composer holds its chat's
    // draft: until then a saved draft may still arrive, and an edit for it
    // would be refused and then replaced by it.
    XCTAssertTrue(draft.composerHolds)
    XCTAssertTrue(draft.show(chat: "chat-cove"))
    XCTAssertFalse(draft.composerHolds, "another chat shows; the composer has not named it")
    XCTAssertNil(draft.told(draft: "Reef draft", chatId: "chat-reef", revision: 2))
    XCTAssertFalse(draft.composerHolds, "still reading the cove's saved draft")
    XCTAssertEqual(draft.told(draft: "Cove draft", chatId: "chat-cove", revision: 2), "Cove draft")
    XCTAssertTrue(draft.composerHolds)
    XCTAssertTrue(draft.show(chat: nil))
    XCTAssertNil(draft.told(draft: "", chatId: nil, revision: 2))
    XCTAssertTrue(draft.composerHolds, "a new chat is a chat too")
  }

  private func sharedCases(_ name: String) throws -> [String: Any] {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent().appendingPathComponent(name)
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
  }

  func testTheBarFollowsTheCoresFooterRule() throws {
    let file = try sharedCases("footer_actions.json")
    let base = file["base"] as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 29)
    for testCase in cases {
      let name = testCase["name"] as! String
      let facts = base.merging(testCase["facts"] as! [String: Any]) { $1 }
      func fact(_ key: String) -> Bool { facts[key] as! Bool }
      let chosen = FooterActions.choose(
        FooterFacts(
          responseCompleted: fact("responseCompleted"), uiStreaming: fact("uiStreaming"),
          chatStreaming: fact("chatStreaming"),
          readOnly: fact("readOnly"), voiceReply: fact("voiceReply"),
          allowsRegenerate: fact("allowsRegenerate"), regenerateAvailable: fact("regenerateAvailable"),
          copyAvailable: fact("copyAvailable"), deleteAvailable: fact("deleteAvailable"),
          hasError: fact("hasError"), hasText: fact("hasText"),
          textLooksLikeError: fact("textLooksLikeError"), hasMessageId: fact("hasMessageId"),
          readAloudPermitted: fact("readAloudPermitted"),
          ttsInitialized: fact("ttsInitialized"), ttsAvailable: fact("ttsAvailable"),
          ttsActiveHere: fact("ttsActiveHere"), ttsPlaying: fact("ttsPlaying"),
          preparingTts: fact("preparingTts"), mergeRunningHere: fact("mergeRunningHere"),
          canMerge: fact("canMerge"), hasUsageReport: fact("hasUsageReport"), canFork: fact("canFork"),
          hermesBranch: fact("hermesBranch"), hermesUndo: fact("hermesUndo"),
          previewingVersion: fact("previewingVersion"), hasShareableText: fact("hasShareableText")),
        rejectsReasoningEffort: { fact("rejectsReasoningEffort") })
      let expected = (testCase["expected"] as! [[String: Any]]).map {
        AnswerActionState(
          action: AnswerAction(rawValue: $0["id"] as! String)!, enabled: $0["enabled"] as! Bool,
          showsStop: $0["stop"] as! Bool)
      }
      XCTAssertEqual(chosen, expected, name)
    }
  }

  func testAQuestionsMenuFollowsTheCoresRule() throws {
    let cases = try sharedCases("message_gates.json")["userMenu"] as! [[String: Any]]
    XCTAssertFalse(cases.isEmpty)
    for testCase in cases {
      XCTAssertEqual(
        QuestionMenu.actions(
          editing: testCase["editing"] as! Bool, readOnly: testCase["readOnly"] as! Bool,
          allowsEdit: testCase["allowsEdit"] as! Bool, deletable: testCase["deletable"] as! Bool
        ).map(\.rawValue),
        testCase["expected"] as! [String], testCase["name"] as! String)
    }
  }

  func testTheFieldTakesNoTypingWhileAnEditIsOnItsWay() {
    XCTAssertTrue(ComposerRules.takesTyping(editing: .typing, composerHolds: false), "an edit is the field's own")
    XCTAssertFalse(
      ComposerRules.takesTyping(editing: .sending, composerHolds: true),
      "what is typed after Send would be lost when the draft comes back")
    XCTAssertTrue(ComposerRules.takesTyping(editing: nil, composerHolds: true))
    XCTAssertFalse(ComposerRules.takesTyping(editing: nil, composerHolds: false), "the draft is still being read")
  }

  func testTheFieldTakesNoTypingWhileDictationWritesTheDraft() {
    XCTAssertFalse(
      ComposerRules.takesTyping(editing: nil, composerHolds: true, dictation: .listening),
      "dictation applies its words only while the draft is what it last wrote")
    XCTAssertFalse(ComposerRules.takesTyping(editing: nil, composerHolds: true, dictation: .starting))
    XCTAssertFalse(ComposerRules.takesTyping(editing: nil, composerHolds: true, dictation: .transcribing))
    XCTAssertTrue(ComposerRules.takesTyping(editing: nil, composerHolds: true, dictation: .idle))
  }

  func testNothingSendsWhileDictationWritesTheDraft() {
    XCTAssertTrue(ComposerRules.sends(dictation: .idle))
    for state in [ChatPageFacts.Dictation.starting, .listening, .transcribing] {
      XCTAssertFalse(ComposerRules.sends(dictation: state), "Done finishes it first: a follow-up waits too")
    }
  }

  func testThePillWhileDictating() {
    XCTAssertEqual(
      DictationFace(.idle),
      DictationFace(leading: .plus, trailing: .microphone, primary: .button, status: nil))
    XCTAssertEqual(
      DictationFace(.starting),
      DictationFace(leading: .cancel(enabled: true), trailing: .done(enabled: false), primary: .meter, status: nil),
      "nothing is recorded yet (a permission prompt may be up): the capsule says nothing and no clock runs")
    XCTAssertEqual(
      DictationFace(.listening),
      DictationFace(leading: .cancel(enabled: true), trailing: .done(enabled: true), primary: .meter, status: .recording))
    XCTAssertEqual(
      DictationFace(.transcribing),
      DictationFace(leading: .cancel(enabled: false), trailing: .working, primary: .meter, status: .transcribing),
      "the words are on their way: nothing to cancel or finish")
  }

  func testSendFollowsTheStandardComposersRuleWithFiles() {
    func file(_ status: ChatPageFacts.TrayItem.Status) -> ChatPageFacts.TrayItem {
      ChatPageFacts.TrayItem(key: "file:/tmp/\(status)", name: "shore.png", status: status)
    }
    let page = ChatPageFacts.TrayItem(key: "context:c1", name: "Tides", context: true, status: .completed)
    XCTAssertTrue(ComposerRules.sendable(text: "", tray: [file(.completed)]), "a file alone is a message")
    XCTAssertFalse(ComposerRules.sendable(text: "", tray: [page]), "context alone is not")
    XCTAssertTrue(ComposerRules.sendable(text: "Tides?", tray: [page]))
    XCTAssertFalse(
      ComposerRules.sendable(text: "Tides?", tray: [file(.completed), file(.uploading)]),
      "Send waits for every file, as the standard page's")
    XCTAssertFalse(ComposerRules.sendable(text: "Tides?", tray: [file(.failed)]), "a failed file is removed first")
    XCTAssertFalse(ComposerRules.sendable(text: " ", tray: []))
    func actions(_ facts: BusyFacts, _ text: String, _ tray: [ChatPageFacts.TrayItem]) -> BusyActions {
      ComposerRules.busyActions(facts, text: text, tray: tray)
    }
    let idle = BusyFacts()
    let answering = BusyFacts(answering: true, stop: true, queue: true)
    XCTAssertEqual(ComposerRules.face(actions(idle, "", [file(.completed)])).disc, .send(enabled: true))
    XCTAssertEqual(ComposerRules.face(actions(idle, "", [page])).disc, .send(enabled: false), "context alone is not")
    XCTAssertEqual(ComposerRules.face(actions(idle, "Tides?", [file(.failed)])).disc, .send(enabled: false))
    XCTAssertEqual(ComposerRules.tap(actions(idle, " ", [file(.completed)]), text: " "), .send(""))
    XCTAssertEqual(ComposerRules.tap(actions(idle, "Tides?", [file(.pending)]), text: "Tides?"), .none)
    // While an answer runs the queue takes a file still uploading, and
    // files alone.
    XCTAssertEqual(
      ComposerRules.tap(actions(answering, "Tides?", [file(.uploading)]), text: "Tides?"), .queue("Tides?"))
    XCTAssertEqual(ComposerRules.tap(actions(answering, "", [file(.uploading)]), text: ""), .queue(""))
    XCTAssertEqual(ComposerRules.tap(actions(answering, "", [page]), text: ""), .stop, "context alone is not")
  }

  func testASendNamesEveryReadyFileAndAllContextNeverAFileOnItsWay() {
    let tray = [
      ChatPageFacts.TrayItem(key: "file:/tmp/a", name: "a.png", status: .completed),
      ChatPageFacts.TrayItem(key: "file:/tmp/b", name: "b.png", status: .uploading, progress: 40),
      ChatPageFacts.TrayItem(key: "file:/tmp/c", name: "c.txt", status: .failed, error: "Upload failed"),
      ChatPageFacts.TrayItem(key: "context:w1", name: "Tides", context: true, status: .completed),
    ]
    XCTAssertEqual(ComposerRules.shownTray(tray), ["file:/tmp/a", "context:w1"])
    XCTAssertEqual(ComposerRules.shownTray([]), [], "named, and empty: the tray is known to be empty")
  }

  func testAFollowUpTakesNothingFromTheTrayAndNamesNone() {
    let tray = [
      ChatPageFacts.TrayItem(key: "file:/tmp/a", name: "a.png", status: .completed),
      ChatPageFacts.TrayItem(key: "file:/tmp/b", name: "b.png", status: .uploading, progress: 40),
      ChatPageFacts.TrayItem(key: "context:w1", name: "Tides", context: true, status: .completed),
    ]
    let draft = ComposerRules.sendTakes(tray, draft: true)
    XCTAssertEqual(draft.files.map(\.key), ["file:/tmp/a"], "the question is drawn with its ready files")
    XCTAssertEqual(draft.shown, ["file:/tmp/a", "context:w1"])
    let followUp = ComposerRules.sendTakes(tray, draft: false)
    XCTAssertEqual(followUp.files.map(\.key), [], "a suggestion is not the draft: its files stay")
    XCTAssertNil(followUp.shown, "and it names no tray: as a follow-up, it takes none of it")
    XCTAssertNil(ComposerRules.sendTakes([], draft: false).shown)
    XCTAssertEqual(ComposerRules.sendTakes([], draft: true).shown, [])
  }

  func testAFileChipGrowsWithTheTextSizeAndAPhotoChipKeepsItsSide() {
    // The caption at the default size (caption 2) and at the largest
    // accessibility size, scaled by the system.
    let regular = 11.0
    let largest = 40.0
    XCTAssertEqual(ChipSize.caption(regular), 11)
    XCTAssertEqual(ChipSize.caption(largest), ChipSize.captionCap, "capped, as the code box's header is")
    XCTAssertEqual(ChipSize.size(image: false, caption: regular), .init(width: 72, height: 72))
    XCTAssertEqual(ChipSize.size(image: true, caption: regular), .init(width: 72, height: 72))
    let file = ChipSize.size(image: false, caption: ChipSize.caption(largest))
    XCTAssertGreaterThan(file.height, 72, "taller: two lines of the name under the symbol")
    XCTAssertGreaterThan(file.width, 72, "wider, so a name keeps more than a few letters a line")
    XCTAssertEqual(
      ChipSize.size(image: true, caption: ChipSize.caption(largest)), .init(width: 72, height: 72),
      "the picture says what it is; VoiceOver has the name")
    XCTAssertEqual(
      ChipSize.rowHeight(images: [true, false], caption: ChipSize.caption(largest)), file.height,
      "one row, as tall as its tallest chip")
    XCTAssertEqual(ChipSize.rowHeight(images: [], caption: regular), 72)
  }

  func testAChipsRemoveTargetIsWholeInsideTheStrip() {
    // Remove's 44-point target, centred `removeInset` inside the chip's
    // corner, reaches past the chip by the rest of its half.
    let reach = ChipSize.removeTarget / 2 - ChipSize.removeInset
    XCTAssertEqual(ChipSize.removeTarget, 44)
    XCTAssertLessThanOrEqual(reach, ChipSize.rowTop, "not cut off above the row")
    XCTAssertLessThanOrEqual(reach, ChipSize.rowTrailing, "not cut off after the last chip")
    XCTAssertLessThanOrEqual(reach, ChipSize.spacing, "not under the next chip")
  }

  func testPlusShowsUntilTheAppSaysItOffersNothing() {
    XCTAssertTrue(ComposerRules.plusShown(attachOffered: nil), "not told yet is not nothing offered")
    XCTAssertFalse(ComposerRules.plusShown(attachOffered: false))
    XCTAssertTrue(ComposerRules.plusShown(attachOffered: true))
  }

  func testTheRecordingTimeReadsAsMinutesAndSeconds() {
    XCTAssertEqual(DictationFace.elapsed(0), "0:00")
    XCTAssertEqual(DictationFace.elapsed(7.9), "0:07")
    XCTAssertEqual(DictationFace.elapsed(65), "1:05")
    XCTAssertEqual(DictationFace.elapsed(-3), "0:00")
  }

  func testAnEditsAnswerEndsOnlyItsOwnSession() {
    var edits = ComposerEditing()
    edits.begin("q1", original: "Low?", conversation: 1)
    let first = edits.send()!
    XCTAssertNil(edits.send(), "one send at a time")
    XCTAssertEqual(edits.state, .sending)
    edits.end()
    edits.begin("q1", original: "Low?", conversation: 1)
    XCTAssertEqual(edits.answered(first, accepted: true), .stale, "a cancelled edit's answer leaves the new one")
    XCTAssertEqual(edits.answered(first, accepted: false), .stale)
    XCTAssertEqual(edits.state, .typing)
    let second = edits.send()!
    XCTAssertEqual(edits.answered(second, accepted: false), .refused)
    XCTAssertEqual(edits.current?.messageId, "q1", "a refused edit stays open with its words")
    XCTAssertEqual(edits.state, .typing)
    let third = edits.send()!
    XCTAssertEqual(edits.answered(third, accepted: true), .accepted)
    XCTAssertNil(edits.current)
  }

  func testARefusedEditIsSaidWithoutLeavingForTheStandardPage() {
    let english = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let words = TranscriptWords(english)
    XCTAssertEqual(words.editRefusal(.composerHolds), english.nativeChatPageNotSent, "said, and the edit stays")
    XCTAssertEqual(words.editRefusal(.notReady), english.nativeChatPageNotSent)
    XCTAssertEqual(words.editRefusal(.replyRunning), english.chatDataControlsResponseRunning)
    XCTAssertNil(words.editRefusal(.chatClosed))
    XCTAssertNil(words.editRefusal(.stopped))
  }

  func testARefusalIsLoggedByItsFixedWordsOnly() {
    let gateway = RpcError(
      code: .conflict, args: ["reason": "generating", "detail": "gull.example said no"],
      debugMessage: "Hermes gateway at gull.example: the tide run is busy")
    XCTAssertEqual(
      RefusalLog.line("edit", gateway, answering: true),
      "edit-refused code=resource.conflict reason=generating page-answering=true held-aside=false")
    XCTAssertEqual(
      RefusalLog.line("send", RpcError(code: .other("gull.custom"), args: ["reason": "Ask the tide desk"]), answering: false),
      "send-refused code=other reason=other page-answering=false held-aside=false",
      "a code or a reason this build does not know is not repeated")
    XCTAssertEqual(
      RefusalLog.line("delete", DeleteTargetChanged(), answering: false, heldAside: true),
      "delete-refused code=none reason=none error=DeleteTargetChanged page-answering=false held-aside=true")
  }

  func testWhatPlaysAlwaysHasAStopOverTheComposer() {
    XCTAssertTrue(ReadingStop.showsOverComposer(.speaking), "the answer's own Stop may be gone or scrolled away")
    XCTAssertTrue(ReadingStop.showsOverComposer(.preparing))
    XCTAssertFalse(ReadingStop.showsOverComposer(.idle))
    XCTAssertFalse(ReadingStop.showsOverComposer(.failed))
  }

  func testTheBarKeepsInlineWhatFitsAndMovesTheRestIntoMore() {
    // Six 44-point actions, the sources capsule, then the pager and More.
    let six = [Double](repeating: 44, count: 6)
    let all = ActionFit.fit(inline: six, sources: 90, fixed: 44 * 3 + 40, available: 600)
    XCTAssertEqual(all, ActionFit.Fit(inline: 6, sourcesInline: true))
    let iPhoneSE = ActionFit.fit(inline: six, sources: 90, fixed: 44 * 3 + 40, available: 288)
    XCTAssertEqual(iPhoneSE, ActionFit.Fit(inline: 0, sourcesInline: true), "the trailing actions go first")
    XCTAssertEqual(
      ActionFit.fit(inline: six, sources: 90, fixed: 44 * 3 + 40, available: 343),
      ActionFit.Fit(inline: 1, sourcesInline: true))
    XCTAssertEqual(
      ActionFit.fit(inline: six, sources: 90, fixed: 44 * 3 + 40, available: 230),
      ActionFit.Fit(inline: 1, sourcesInline: false), "then the sources, which More lists; their room goes to an action")
    XCTAssertEqual(
      ActionFit.fit(inline: [], sources: nil, fixed: 400, available: 300),
      ActionFit.Fit(inline: 0, sourcesInline: false), "what cannot go into More stays")
    // At every width, what is drawn fits, or nothing more can move.
    for available in stride(from: 100.0, through: 700, by: 7) {
      let fit = ActionFit.fit(inline: six, sources: 90, fixed: 172, available: available)
      let used = six.prefix(fit.inline).reduce(0, +) + (fit.sourcesInline ? 90 : 0) + 172
      XCTAssertTrue(used <= available || (fit.inline == 0 && !fit.sourcesInline), "\(available)")
      if fit.inline < 6 { XCTAssertGreaterThan(used + six[fit.inline], available, "kept as many as fit") }
      XCTAssertEqual(fit.sourcesInline, available >= 262, "the sources go only when they cannot fit at all")
    }
    // The version pager counts at its label's one-line width, measured from
    // its text in the footnote style's font (13 points by default, 44 at the
    // largest size): ‹, the label, › and More.
    func count(_ text: String, size: Double) -> Double {
      let font = CTFontCreateUIFontForLanguage(.system, size, nil)!
      return ActionFit.lineWidth(text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
    }
    // On a 402-point iPhone, five actions beside "2 / 2" do not all fit:
    // one goes into More.
    XCTAssertEqual(count("2 / 2", size: 13), 27, accuracy: 1)
    XCTAssertEqual(
      ActionFit.fit(
        inline: [Double](repeating: 44, count: 5), sources: nil, fixed: 44 + count("2 / 2", size: 13) + 44 + 44,
        available: 370),
      ActionFit.Fit(inline: 4, sourcesInline: false))
    // At the largest size "12 / 12" and More (61) still fit the smallest
    // iPhone (320 points, 288 inside).
    XCTAssertGreaterThan(count("12 / 12", size: 44), count("2 / 2", size: 44), "it grows with the count")
    for available in [288.0, 343, 370, 408] {
      let fixed = 44 + count("12 / 12", size: 44) + 44 + 61
      let fit = ActionFit.fit(inline: [Double](repeating: 72, count: 5), sources: 60, fixed: fixed, available: available)
      let used = Double(fit.inline) * 72 + (fit.sourcesInline ? 60 : 0) + fixed
      XCTAssertLessThanOrEqual(used, available, "\(available)")
    }
  }

  func testUsageListsWhatFlutterListsInItsOrder() {
    let english = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let rows = UsageRows.rows(
      ChatUsageDto(
        generationPerSecond: 42.25, generationTokens: 300, promptTokens: 1_200, totalSeconds: 7.5,
        contextLength: 131_072, contextTokens: 32_000),
      strings: english)
    XCTAssertEqual(
      rows.map(\.label),
      [english.usageContextWindow, english.usageTokenGeneration, english.usagePromptEval, english.usageTotalDuration])
    XCTAssertEqual(rows[0].value, "24% · 32K of 128K", "131,072 tokens are named 128K, as models advertise them")
    XCTAssertEqual(rows[1].value, "42.2 t/s")
    XCTAssertEqual(rows[1].detail, "300 tokens", "a rate leads, its count under it")
    XCTAssertEqual(rows[2].value, "1,200 tokens")
    XCTAssertEqual(rows[3].value, "7.50s")
  }

  func testTheBarIsLaidOutByTheCoresRule() throws {
    let cases = try sharedCases("message_action_layout.json")["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 9)
    for testCase in cases {
      let layout = ActionLayout.layout(
        testCase["available"] as! [String], preferred: testCase["preferred"] as? [String])
      let name = testCase["name"] as! String
      XCTAssertEqual(layout.inline, testCase["inline"] as! [String], name)
      XCTAssertEqual(layout.more, testCase["more"] as! [String], name)
    }
  }

  func testACodingAgentsAnswerIsNotRegenerated() {
    XCTAssertTrue(RegenerateOffer.isTerminalAgentModelId("agent:box-1:codex:gpt-5"))
    XCTAssertTrue(RegenerateOffer.isTerminalAgentModelId("agent:my%20box:claude:sonnet"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent::codex:gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box::gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box:codex:"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box%zz:codex:gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("tide-model"))
    XCTAssertFalse(RegenerateOffer.allows(chatRegenerates: false, answerModel: "tide-model"))
    XCTAssertTrue(RegenerateOffer.allows(chatRegenerates: true, answerModel: nil))
  }

  func testTheReadingPlaceIsTheFirstMessageWhoseTopShowsOrTheEnd() {
    let rows = [
      ReadingPlace.Row(id: "a1", top: -300, bottom: 40),
      ReadingPlace.Row(id: "q2", top: 40, bottom: 90),
      ReadingPlace.Row(id: "a2", top: 90, bottom: 900),
    ]
    XCTAssertEqual(ReadingPlace.choose(rows: rows, listTop: 0, listBottom: 700, atEnd: true), .end)
    XCTAssertEqual(
      ReadingPlace.choose(rows: rows, listTop: 0, listBottom: 700, atEnd: false),
      .message(id: "q2", offset: 40), "not the long answer above it, cut at the top")
    XCTAssertEqual(
      ReadingPlace.choose(rows: [ReadingPlace.Row(id: "a2", top: -800, bottom: 1_600)], listTop: 0, listBottom: 700, atEnd: false),
      .inside(id: "a2", fraction: 800.0 / 2_400), "inside one long answer: how far through it, not points")
    XCTAssertEqual(
      ReadingPlace.choose(rows: [ReadingPlace.Row(id: "a2", top: -900, bottom: 1_100)], listTop: 100, listBottom: 700, atEnd: false),
      .inside(id: "a2", fraction: 0.5), "measured from the list's top")
    XCTAssertNil(ReadingPlace.choose(rows: [], listTop: 0, listBottom: 700, atEnd: false))

    // One long answer in chunks: only the chunk at the list's top is drawn,
    // the others carry absurd estimated heights. How far through is read
    // from the text: 1,000 units above, a tenth of the next 1,000, of 4,000.
    let pieces = [
      ReadingPlace.Piece(text: 1_000, top: -5_040, bottom: -40, measured: false),
      ReadingPlace.Piece(text: 1_000, top: -40, bottom: 360, measured: true),
      ReadingPlace.Piece(text: 2_000, top: 360, bottom: 100_360, measured: false),
    ]
    let long = ReadingPlace.Row(id: "a2", top: -5_040, bottom: 100_360, pieces: pieces)
    guard
      case .inside(let id, let fraction) = ReadingPlace.choose(
        rows: [long], listTop: 0, listBottom: 700, atEnd: false)
    else { return XCTFail("inside the answer") }
    XCTAssertEqual(id, "a2")
    XCTAssertEqual(fraction, 0.275, accuracy: 1e-9, "by its text, not its estimated heights")
    // Still streaming: 2,000 units received are not drawn yet here, and
    // Flutter draws everything received.
    let streaming = ReadingPlace.Row(
      id: "a2", top: -5_040, bottom: 360, pieces: Array(pieces.prefix(2)), unreleased: 2_000)
    guard
      case .inside(_, let live) = ReadingPlace.choose(
        rows: [streaming], listTop: 0, listBottom: 700, atEnd: false)
    else { return XCTFail("inside the streaming answer") }
    XCTAssertEqual(live, 0.275, accuracy: 1e-9, "over all the text received")
    // A message whose top shows still wins, in points (exact in both pages).
    XCTAssertEqual(
      ReadingPlace.choose(
        rows: [long, ReadingPlace.Row(id: "q3", top: 650, bottom: 690)], listTop: 0, listBottom: 700,
        atEnd: false),
      .message(id: "q3", offset: 650))
  }
}
