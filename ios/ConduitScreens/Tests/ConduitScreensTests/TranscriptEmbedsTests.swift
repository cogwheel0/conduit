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
    ] {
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
    embeds.onAccountsChanged = { heard += 1 }
    host.send(.accountsChanged(AccountsChanged()), named: "accounts.changed")
    XCTAssertEqual(heard, 1)
  }
}
