import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A tool's web content on the chat page: an answer's embeds and a tool
/// call's become cards that open the core's page in a sheet, an MCP App
/// still opens the standard page, and the page is asked for only while the
/// chat and account that asked are shown. The host is a fake; every page
/// and address is invented.
@MainActor
final class TranscriptEmbedsTests: XCTestCase {
  private let host = FakeHost()
  private let html = EmbedDto(kind: .html, source: "<p>High tide at noon.</p>")
  private let page = EmbedDto(kind: .url, source: "https://tides.example/harbour")
  private let app = EmbedDto(
    kind: .mcpApp, app: McpAppDto(serverId: "tides", toolName: "tide_chart", binding: "b1"))

  private func row(_ parts: [TranscriptRow.Part]) -> TranscriptRow {
    TranscriptRow(id: "a1", kind: .answer, parts: parts, header: nil, ownsBar: false, live: false)
  }

  func testAnAnswersEmbedsAreCardsAndAnMcpAppStepsAside() {
    let block = MessageBlockDto(
      kind: .embeds,
      embeds: [html, app, EmbedDto(kind: .html, source: " "), EmbedDto(kind: .unknown("hologram")), page])
    let text = MessageBlockDto(kind: .text, markdown: "Here is the chart.")
    XCTAssertEqual(TranscriptModel.parts([text, block]), [.markdown("Here is the chart."), .block(block)])
    XCTAssertEqual(
      TranscriptModel.parts([MessageBlockDto(kind: .embeds, embeds: [])]), [], "nothing to show: no part")
    let items = TranscriptItems.items([row([.markdown("Here is the chart."), .block(block)])])
    XCTAssertEqual(items.map(\.id), ["a1/p0/c0", "a1/p1/e0", "a1/p1/e1", "a1/p1/e4"])
    XCTAssertEqual(
      items.dropFirst().map(\.content),
      [.embed(html, tool: false), .aside(.mcpApp("tide_chart")), .embed(page, tool: false)],
      "an empty page and a kind this build does not know are left out")
  }

  /// A tool call's embeds sit under its line, open or not, once the call is
  /// done; an MCP App among them steps aside as an answer's does.
  func testAToolCallsEmbedsFollowItsLineOnceDone() {
    let done = ToolCallDto(name: "tide_chart", done: true, shownEmbeds: [html, app])
    let running = ToolCallDto(name: "harbour_cam", pending: true, shownEmbeds: [page])
    let plain = ToolCallDto(name: "tide_table", done: true)
    let tools = MessageBlockDto(kind: .toolCalls, calls: [done, running, plain])
    XCTAssertEqual(
      TranscriptItems.items([row([.block(tools)])]).map(\.id), ["a1/p0", "a1/p0/t0/e0", "a1/p0/t0/e1"])
    let open = TranscriptItems.items([row([.block(tools)])], open: ["a1/p0"])
    XCTAssertEqual(open.map(\.id), ["a1/p0", "a1/p0/x", "a1/p0/t0/e0", "a1/p0/t0/e1"])
    XCTAssertEqual(open[2].content, .embed(html, tool: true))
    XCTAssertEqual(open[3].content, .aside(.mcpApp("tide_chart")))
    var finished = running
    finished.pending = false
    finished.done = true
    let later = MessageBlockDto(kind: .toolCalls, calls: [done, finished])
    XCTAssertEqual(
      TranscriptItems.items([row([.block(later)])]).last?.content, .embed(page, tool: true),
      "the page shows once its call is done")
  }

  /// A card is a cell of its own: never a line's or an aside's reused.
  func testACardHasItsOwnCell() {
    let kind = TranscriptItem.Content.embed(html, tool: false).reuseKind
    XCTAssertTrue(TranscriptItem.Content.reuseKinds.contains(kind))
    XCTAssertEqual(kind, TranscriptItem.Content.embed(page, tool: true).reuseKind)
    for other in [
      TranscriptItem.Content.aside(.mcpApp("tide_chart")), .block(MessageBlockDto(kind: .toolCalls), open: false),
      .artifact(card),
    ] {
      XCTAssertTrue(TranscriptItem.Content.reuseKinds.contains(other.reuseKind))
      XCTAssertNotEqual(kind, other.reuseKind)
    }
  }

  // MARK: The page, from the core

  private var shown: (chatId: String?, conversation: Int) = ("c1", 1)

  private func documents() -> EmbedDocuments {
    EmbedDocuments(client: host) { [unowned self] in self.shown }
  }

  func testThePageIsTheCoresForTheEmbedAsked() async {
    let document = EmbedDocument(html: "<!DOCTYPE html><p>frame</p>", baseUrl: "https://embed.conduit.local/")
    host.answer(Methods.EmbedsDocument.self, document)
    let outcome = await documents().document(page)
    XCTAssertEqual(outcome, .page(document))
    XCTAssertEqual(host.params(Methods.EmbedsDocument.self), [EmbedDocumentQuery(embed: page)])
  }

  /// Refused (an address with no page, a signed-out session): the sheet
  /// says it could not load. No host at all: the same, with nothing asked.
  func testARefusalIsAFailure() async {
    host.fail(Methods.EmbedsDocument.self, .invalidParams)
    let outcome = await documents().document(EmbedDto(kind: .url, source: "https://"))
    XCTAssertEqual(outcome, .failed)
    let unhosted = EmbedDocuments(client: nil) { ("c1", 1) }
    let none = await unhosted.document(html)
    XCTAssertEqual(none, .failed)
  }

  /// The page asked for while another chat opens, or another account signs
  /// in, is not shown: the sheet that asked has closed.
  func testAReplyAfterTheChatOrAccountChangedIsIgnored() async {
    host.answer(Methods.EmbedsDocument.self, EmbedDocument(html: "<p>frame</p>", baseUrl: "https://embed.conduit.local/"))
    let embeds = documents()
    host.hold(Methods.EmbedsDocument.self)
    let otherChat = Task { await embeds.document(html) }
    let held = await host.untilHeld(Methods.EmbedsDocument.self)
    XCTAssertTrue(held)
    shown = ("c2", 2)
    host.release(Methods.EmbedsDocument.self)
    let first = await otherChat.value
    XCTAssertEqual(first, .ignored)

    host.hold(Methods.EmbedsDocument.self)
    let otherAccount = Task { await embeds.document(html) }
    let heldAgain = await host.untilHeld(Methods.EmbedsDocument.self)
    XCTAssertTrue(heldAgain)
    host.send(.accountsChanged(AccountsChanged()), named: "accounts.changed")
    host.release(Methods.EmbedsDocument.self)
    let second = await otherAccount.value
    XCTAssertEqual(second, .ignored)

    // With nothing asked, the open sheet hears of it too: its page was the
    // earlier account's.
    var heard = 0
    embeds.onAccountsChanged = { _ in heard += 1 }
    host.send(.accountsChanged(AccountsChanged()), named: "accounts.changed")
    XCTAssertEqual(heard, 1)
  }

  // MARK: Pages the model made

  private let card = MadeArtifactDto(id: "0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10", title: "Gift card")

  private func opened(_ id: String) -> ArtifactDocument {
    ArtifactDocument(
      html: "<p>Card</p>", baseUrl: "https://embed.conduit.local/",
      webAddress: "https://chat.example.com/artifacts/a1", pageId: id)
  }

  /// Each a row of its own that keeps its id while the answer changes others.
  func testArtifactsAreRows() {
    let list = MadeArtifactDto(id: "1c7a3d2f-7b64-4a1f-9a66-4d2a7a2a8a21", title: "Packing")
    let block = MessageBlockDto(kind: .madeArtifacts, madeArtifacts: [card, list])
    XCTAssertEqual(TranscriptModel.parts([block]), [.block(block)])
    XCTAssertEqual(TranscriptModel.parts([MessageBlockDto(kind: .madeArtifacts, madeArtifacts: [])]), [])
    let items = TranscriptItems.items([row([.block(block)])])
    XCTAssertEqual(items.map(\.id), ["a1/p0/a\(card.id)", "a1/p0/a\(list.id)"])
    XCTAssertEqual(items.map(\.content), [.artifact(card), .artifact(list)])
  }

  func testAnArtifactOpensInTheLookAndLanguageOfThePageAndCanSave() async {
    host.answer(Methods.EmbedsArtifact.self, opened("p1"))
    let outcome = await documents().artifact(card, dark: true, locale: "de")
    XCTAssertEqual(outcome, .page(opened("p1")))
    XCTAssertEqual(
      host.params(Methods.EmbedsArtifact.self),
      [ArtifactDocumentQuery(artifact: card, theme: "dark", locale: "de", saves: true)])
  }

  /// The reason is the core's, and a page too large opens in the browser.
  func testARefusedArtifactSaysWhy() {
    let large = ArtifactRefusal(
      RpcError(code: .serverError, args: ["reason": "tooLarge", "webAddress": "https://chat.example.com/artifacts/a1"]))
    XCTAssertEqual(large, ArtifactRefusal(reason: .tooLarge, webAddress: "https://chat.example.com/artifacts/a1"))
    XCTAssertFalse(large.canRetry)
    XCTAssertTrue(ArtifactRefusal(RpcError(code: .offline, args: ["reason": "offline"])).canRetry)
    XCTAssertEqual(ArtifactRefusal(RpcError(code: .invalidParams)), ArtifactRefusal(reason: .failed))
  }

  /// `accounts.changed` comes for a lost connection too, with the same word for
  /// who is in charge: the page opens. Where the host can't say who is, it may
  /// be another account's: it is given back.
  func testAnArtifactOpensThroughAChangeOfTheConnectionButNotInDoubt() async {
    for (word, opens) in [("avery", true), ("", false)] {
      let host = FakeHost()
      host.answer(Methods.EmbedsArtifact.self, opened("p1"))
      host.answer(Methods.EmbedsArtifactMessage.self, ArtifactPageAnswer())
      let embeds = EmbedDocuments(client: host) { ("c1", 1) }
      host.send(.accountsChanged(AccountsChanged(inCharge: "avery")), named: "accounts.changed")
      host.hold(Methods.EmbedsArtifact.self)
      let asked = Task { await embeds.artifact(card, dark: false, locale: "en") }
      let held = await host.untilHeld(Methods.EmbedsArtifact.self)
      XCTAssertTrue(held)
      host.send(.accountsChanged(AccountsChanged(inCharge: word)), named: "accounts.changed")
      host.release(Methods.EmbedsArtifact.self)
      let outcome = await asked.value
      XCTAssertEqual(outcome, opens ? .page(opened("p1")) : .ignored)
      XCTAssertEqual(
        host.params(Methods.EmbedsArtifactMessage.self),
        opens ? [] : [ArtifactPageMessage(pageId: "p1", closed: true)])
    }
  }

  /// Opened for another chat, the page is closed at the core as well.
  func testAnArtifactThatArrivesTooLateIsClosed() async {
    host.answer(Methods.EmbedsArtifact.self, opened("p1"))
    host.answer(Methods.EmbedsArtifactMessage.self, ArtifactPageAnswer())
    let embeds = documents()
    host.hold(Methods.EmbedsArtifact.self)
    let asked = Task { await embeds.artifact(card, dark: false, locale: "en") }
    let held = await host.untilHeld(Methods.EmbedsArtifact.self)
    XCTAssertTrue(held)
    shown = ("c2", 2)
    host.release(Methods.EmbedsArtifact.self)
    let outcome = await asked.value
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(
      host.params(Methods.EmbedsArtifactMessage.self), [ArtifactPageMessage(pageId: "p1", closed: true)])
  }

  /// The sheet went while its page was asked for: a page that comes after that
  /// is given back.
  func testAnArtifactThatComesAfterItsSheetIsGivenBack() async {
    host.answer(Methods.EmbedsArtifact.self, opened("p1"))
    host.answer(Methods.EmbedsArtifactMessage.self, ArtifactPageAnswer())
    let embeds = documents()
    host.hold(Methods.EmbedsArtifact.self)
    let asked = Task { await embeds.artifact(card, dark: false, locale: "en") }
    let held = await host.untilHeld(Methods.EmbedsArtifact.self)
    XCTAssertTrue(held)
    asked.cancel()
    host.release(Methods.EmbedsArtifact.self)
    let outcome = await asked.value
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(
      host.params(Methods.EmbedsArtifactMessage.self), [ArtifactPageMessage(pageId: "p1", closed: true)])
  }

  /// Two changes refused together: the page takes each answer whole, though it
  /// runs a script only after a while.
  func testTwoAnswersReachAPageOneAfterTheOther() async {
    var ran = ""
    let run = { (script: String) in
      await Task.yield()
      ran += script + "\n"
    }
    let first = ArtifactPageAnswer(deliver: ["{\"state\":1}", "</first>"])
    async let one: Void = first.handOver(run: run)
    async let other: Void = ArtifactPageAnswer(deliver: ["second", "\u{2028}"]).handOver(run: run)
    _ = await (one, other)
    await ArtifactPageAnswer().handOver(run: run)
    let calls = ran.split(separator: "\n").filter { $0 != "null" }
    XCTAssertEqual(calls.count, 4)
    XCTAssertEqual(calls.first { $0.contains("state") }, #"conduitDeliver("{\"state\":1}");"#)
    let starts = calls.map { $0.contains("state") || $0.contains("first") }
    XCTAssertTrue([[true, true, false, false], [false, false, true, true]].contains(starts), "\(calls)")
  }

  /// Where the page goes with its account, the changes nothing is known of are
  /// said: the one the question is about too, until its answer is replied to.
  func testChangesWithoutAWordOfTheCoreAreUnsettled() {
    let change = ArtifactPageMessage(pageId: "p1", payload: "{}")
    let answer = ArtifactPageMessage(pageId: "p1", allow: true)
    let gone = ArtifactPageAnswer(closed: true)
    let rows: [(String, [(ArtifactPageMessage, ArtifactPageAnswer?)], unsettled: Bool)] = [
      ("nothing changed", [(ArtifactPageMessage(pageId: "p1"), gone)], false),
      ("saved", [(change, ArtifactPageAnswer())], false),
      ("on its way", [(change, nil)], true),
      ("the page went", [(change, gone)], true),
      ("asked about", [(change, ArtifactPageAnswer(ask: "Packing"))], true),
      ("allowed, saved", [(change, ArtifactPageAnswer(ask: "Packing")), (answer, ArtifactPageAnswer())], false),
      ("allowed, the page went", [(change, ArtifactPageAnswer(ask: "Packing")), (answer, gone)], true),
      ("one of two saved", [(change, ArtifactPageAnswer()), (change, gone)], true),
      ("a link", [(ArtifactPageMessage(pageId: "p1", link: "https://example.com/"), ArtifactPageAnswer())], false),
    ]
    for (name, exchange, unsettled) in rows {
      var saves = UnsettledSaves()
      for (message, reply) in exchange {
        saves.sent(message)
        if let reply { saves.answered(message, reply) }
      }
      XCTAssertEqual(!saves.isEmpty, unsettled, name)
    }
  }

  /// A call that failed settles nothing, and the page keeps the change with the
  /// core's own words for it. The one the question was about, too, where its
  /// answer failed.
  func testAChangeWhoseCallFailedIsNotKnown() async throws {
    let embeds = documents()
    let change = ArtifactPageMessage(pageId: "p1", payload: #"{"type":"set","id":7,"key":"done","value":"socks"}"#)
    let answer = ArtifactPageMessage(pageId: "p1", allow: true)
    host.fail(Methods.EmbedsArtifactMessage.self, .serverError)
    let failed = await embeds.send(change)
    XCTAssertNil(failed)
    host.answers[Methods.EmbedsArtifactMessage.name] = nil
    host.answer(Methods.EmbedsArtifactMessage.self, ArtifactPageAnswer())
    let given = await embeds.send(change)
    XCTAssertEqual(given, ArtifactPageAnswer())

    let words = "Check it"
    let told = [
      #"{"error":"Check it","id":7,"kept":true,"type":"result"}"#, #"{"note":"Check it","type":"saving"}"#,
    ]
    var saves = UnsettledSaves()
    saves.sent(change)
    XCTAssertEqual(saves.failed(change, words: words).deliver, told)
    XCTAssertFalse(saves.isEmpty)

    saves = UnsettledSaves()
    saves.sent(change)
    saves.answered(change, ArtifactPageAnswer(ask: "Packing"))
    saves.sent(answer)
    XCTAssertEqual(saves.failed(answer, words: words).deliver, told)
    XCTAssertFalse(saves.isEmpty)
    XCTAssertEqual(saves.failed(ArtifactPageMessage(pageId: "p1"), words: words).deliver, [])
  }
}
