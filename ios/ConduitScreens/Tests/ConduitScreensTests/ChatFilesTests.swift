import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A message's file on the chat page: what it does with each, and opening
/// one a server holds for the chat and account it was asked in.
@MainActor
final class ChatFilesTests: XCTestCase {
  private var host: FakeHost!
  private var shown: (chatId: String?, conversation: Int) = ("trip", 1)

  override func setUp() async throws {
    host = FakeHost()
    shown = ("trip", 1)
  }

  private func files() -> ChatFiles {
    ChatFiles(client: host) { [unowned self] in self.shown }
  }

  private let tides = ChatFileDto(
    name: "tides.html", contentType: "text/html",
    terminal: ChatFileTerminalDto(serverId: "box", path: "/srv/harbour/tides.html", modelId: "nova-reply"))

  private func answerTerminal(_ content: TerminalFileContent) {
    host.answer(Methods.TerminalAttach.self, TerminalAttached(handle: "h1"))
    host.answer(Methods.TerminalRead.self, content)
    host.answer(Methods.TerminalDetach.self, OkResult(ok: true))
  }

  /// Read from the terminal it names, for the open chat and the answer's
  /// model; a page is its source, and the handle does not stay behind.
  func testATerminalsFileIsReadFromTheTerminalItNames() async {
    answerTerminal(TerminalFileContent(name: "tides.html", contentType: "text/plain", text: "<h1>Tides</h1>"))
    let opened = await files().open(tides)
    XCTAssertEqual(opened, .words(Data("<h1>Tides</h1>".utf8)))
    XCTAssertEqual(
      host.params(Methods.TerminalAttach.self),
      [TerminalAttach(serverId: "box", scopeId: "trip", modelId: "nova-reply")])
    XCTAssertEqual(
      host.params(Methods.TerminalRead.self), [TerminalPath(handle: "h1", path: "/srv/harbour/tides.html")])
    for _ in 0..<50 where host.count(Methods.TerminalDetach.self) == 0 { await Task.yield() }
    XCTAssertEqual(host.params(Methods.TerminalDetach.self), [TerminalHandleRef(handle: "h1")])
    XCTAssertTrue(host.fetches.isEmpty)
  }

  /// What a model wrote is never drawn as a page, whatever its name or the
  /// terminal's type says; Quick Look goes by the ending, so what is shown
  /// always has one of its kind; and any other file is not shown.
  func testAFileIsShownByItsNameAndItsType() {
    let octets = "application/octet-stream"
    for (name, type, shown) in [
      ("tides.html", "text/plain", .words),
      ("tides", "text/html; charset=utf-8", .words),
      ("chart.png", "image/svg+xml", .words),
      ("tides.dat", "application/xhtml+xml", .words),
      ("tides.html", octets, .words),
      ("TIDES.HTM", "", .words),
      ("tides.xhtml", octets, .words),
      ("chart.svg", octets, .words),
      ("feed.xml", "image/png", .words),
      ("/srv/tides.html ", octets, .words),
      ("notes.txt", octets, .words),
      ("tides.json", "application/json", .words),
      ("chart.png", "image/png", .file("chart.png")),
      ("chart.png", octets, .file("chart.png")),
      ("shanty.mp3", "audio/mpeg", .file("shanty.mp3")),
      ("ferry.mov", "video/quicktime", .file("ferry.mov")),
      ("ferry.pdf", "application/pdf", .file("ferry.pdf")),
      ("ferry", "application/pdf", .file("ferry.pdf")),
      ("ferry.docx", "application/pdf", .file("ferry.docx.pdf")),
      ("chart.png", "application/pdf", .file("chart.png.pdf")),
      ("chart.jpg", "image/png", .file("chart.jpg.png")),
      ("shanty.mp3", "image/png", .file("shanty.mp3.png")),
      ("photo.jpeg", "image/jpeg", .file("photo.jpeg")),
      ("shanty.m4a", "audio/mp4", .file("shanty.m4a")),
      ("shanty.wav", "audio/x-wav", .file("shanty.wav")),
      ("heron.heic", "image/heic", .file("heron.heic")),
      ("ferry.mp4", "video/mp4", .file("ferry.mp4")),
      ("ferry.webarchive", "image/png", .file("ferry.webarchive.png")),
      ("ferry.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .not),
      ("harbour.zip", "application/zip", .not),
      ("chart.png", "application/zip", .not),
      ("harbour.webarchive", octets, .not),
      ("harbour", octets, .not),
    ] as [(String, String, PreviewName.Shown)] {
      XCTAssertEqual(PreviewName.shown(name, contentType: type), shown, "\(name), \(type)")
    }
  }

  /// The shared cases (`packages/conduit_core/test/fixtures/preview_source.json`).
  func testAHeldPageIsShownAsItsSource() throws {
    struct Cases: Decodable {
      struct Case: Decodable { var name: String, contentType: String?, shown: String }
      var cases: [Case]
    }
    let file = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("packages/conduit_core/test/fixtures/preview_source.json")
    let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: file)).cases
    XCTAssertGreaterThan(cases.count, 20)
    for one in cases {
      let shown: PreviewName.Shown = one.shown == "source" ? .words : one.shown == "none" ? .not : .file(one.name)
      XCTAssertEqual(
        PreviewName.held(one.name, contentType: one.contentType), shown, "\(one.name), \(one.contentType ?? "no type")")
    }
  }

  /// A server's page is given as its source, its other files as they are.
  func testAServersPageIsReadAsItsSource() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    let page = Data("<h1>Tides</h1>".utf8)
    for (name, type, opened) in [
      ("tides.html", "application/octet-stream", .words(page)),
      ("tides.docx", "application/octet-stream", .file(page, contentType: "application/octet-stream")),
      ("tides.webarchive", "application/x-webarchive", .failed),
    ] as [(String, String, ChatFiles.Opened)] {
      host.fetchAnswers[path] = [.success(FetchedBytes(body: page, contentType: type))]
      let read = await files().open(ChatFileDto(id: "file-tides", name: name))
      XCTAssertEqual(read, opened, name)
    }
  }

  /// A picture in the chat follows the same rule, by the type its address
  /// says where it has none of its own.
  func testAPictureInTheChatIsReadByTheSameRule() {
    let data = Data("<svg/>".utf8)
    for (name, type, address, opened) in [
      ("image", nil, "image/svg+xml;base64", .words(data)),
      ("image", "", "image/svg+xml;charset=utf-8;base64", .words(data)),
      ("image", "application/octet-stream", "image/svg+xml;base64", .words(data)),
      ("image", "image/svg+xml", "image/png;base64", .words(data)),
      ("image", nil, "application/x-webarchive;base64", .failed),
      ("ferry.webarchive", nil, "image/png;base64", .failed),
      ("image", nil, "image/png;base64", .file(data, contentType: "image/png")),
      ("image", "image/jpeg", "image/png;base64", .file(data, contentType: "image/jpeg")),
      ("image", nil, ";base64", .file(data, contentType: "")),
    ] as [(String, String?, String, ChatFiles.Opened)] {
      let dataUrl = "data:\(address),PHN2Zy8+"
      let file = ChatFileDto(name: name, image: true, contentType: type, dataUrl: dataUrl)
      XCTAssertEqual(ChatFileWay(file), .inline(dataUrl: dataUrl))
      XCTAssertEqual(ChatFiles.inline(file, data, dataUrl: dataUrl), opened, "\(name), \(type ?? "no type"), \(address)")
    }
  }

  /// A name on disk has room for 255 bytes: a longer one is cut between
  /// characters, and keeps its ending.
  func testALongNameIsCutToWhatADiskTakes() {
    let kana = String(repeating: "\u{6F6E}", count: 83)
    for (name, kept) in [
      ("\(kana).png.pdf", "\(kana).p.pdf"),
      ("\(kana)\(kana).pdf", "\(kana).pdf"),
      ("\(kana).png", "\(kana).png"),
    ] {
      let file = PreviewName.file(name, contentType: nil, fallback: "File")
      XCTAssertEqual(file, kept)
      XCTAssertLessThanOrEqual(file.utf8.count, 255)
    }
  }

  /// Read as bytes: a page as its text, a PDF as itself, and one not shown
  /// here fails.
  func testATerminalsBytesAreShownByThatRule() async {
    let data = Data("x".utf8)
    for (name, type, opened) in [
      ("tides.html", "application/octet-stream", .words(data)),
      ("ferry", "application/pdf", .file(data, contentType: "application/pdf", name: "ferry.pdf")),
      ("harbour.zip", "application/zip", .failed),
    ] as [(String, String, ChatFiles.Opened)] {
      answerTerminal(TerminalFileContent(name: name, contentType: type, base64: data.base64EncodedString()))
      let file = ChatFileDto(name: name, terminal: ChatFileTerminalDto(serverId: "box", path: "/srv/\(name)"))
      let read = await files().open(file)
      XCTAssertEqual(read, opened, name)
    }
  }

  /// The tap ends while the terminal is attached: the host attaches it all
  /// the same, so its handle is let go when it comes, and nothing is read.
  func testATerminalAttachedForNobodyIsLetGo() async {
    answerTerminal(TerminalFileContent(name: "tides.html", contentType: "text/plain", text: "High water"))
    host.hold(Methods.TerminalAttach.self)
    defer { host.unhold(Methods.TerminalAttach.self) }
    let files = files()
    let tap = Task { await files.open(tides) }
    let held = await host.untilHeld(Methods.TerminalAttach.self)
    XCTAssertTrue(held)
    tap.cancel()
    files.forget()
    host.release(Methods.TerminalAttach.self)
    let opened = await tap.value
    XCTAssertEqual(opened, .ignored)
    for _ in 0..<50 where host.count(Methods.TerminalDetach.self) == 0 { await Task.yield() }
    XCTAssertEqual(host.params(Methods.TerminalDetach.self), [TerminalHandleRef(handle: "h1")])
    XCTAssertEqual(host.count(Methods.TerminalRead.self), 0)
  }

  /// Two answers of a terminal made per model name one path: each has a file
  /// of its own there, so the second tap is another, and the last one opens.
  func testTheSamePathOfAnotherModelIsAnotherFile() async {
    answerTerminal(TerminalFileContent(name: "tides.html", contentType: "text/plain", text: "High water"))
    host.hold(Methods.TerminalRead.self)
    defer { host.unhold(Methods.TerminalRead.self) }
    let files = files()
    let first = Task { await files.open(tides) }
    let held = await host.untilHeld(Methods.TerminalRead.self)
    XCTAssertTrue(held)
    host.unhold(Methods.TerminalRead.self)
    var other = tides
    other.terminal?.modelId = "elm-reply"
    XCTAssertNotEqual(files.opening, ChatFileWay(other), "its chip shows no spinner")
    let opened = await files.open(other)
    XCTAssertEqual(opened, .words(Data("High water".utf8)))
    XCTAssertEqual(host.params(Methods.TerminalAttach.self).map(\.modelId), ["nova-reply", "elm-reply"])
    host.release(Methods.TerminalRead.self)
    let replaced = await first.value
    XCTAssertEqual(replaced, .ignored)
  }

  /// A PDF is one file whatever page of it is named, also while it arrives.
  func testAnotherPageOfAFileIsTheSameFile() async {
    answerTerminal(TerminalFileContent(name: "tides.html", contentType: "text/plain", text: "High water"))
    host.hold(Methods.TerminalRead.self)
    defer { host.unhold(Methods.TerminalRead.self) }
    let files = files()
    let first = Task { await files.open(tides) }
    let held = await host.untilHeld(Methods.TerminalRead.self)
    XCTAssertTrue(held)
    host.unhold(Methods.TerminalRead.self)
    var paged = tides
    paged.terminal?.page = 3
    XCTAssertEqual(files.opening, ChatFileWay(paged))
    let again = await files.open(paged)
    XCTAssertNil(again)
    host.release(Methods.TerminalRead.self)
    let opened = await first.value
    XCTAssertEqual(opened, .words(Data("High water".utf8)))
  }

  /// A terminal the account does not have, or a file gone from it.
  func testATerminalsFileThatCannotBeReadFails() async {
    host.fail(Methods.TerminalAttach.self, .notFound)
    let unknown = await files().open(tides)
    XCTAssertEqual(unknown, .failed)
    XCTAssertEqual(host.count(Methods.TerminalRead.self), 0)

    host.answer(Methods.TerminalAttach.self, TerminalAttached(handle: "h1"))
    host.answer(Methods.TerminalDetach.self, OkResult(ok: true))
    host.fail(Methods.TerminalRead.self, .notFound)
    let gone = await files().open(tides)
    XCTAssertEqual(gone, .failed)
  }

  private let report = ChatFileDto(id: "file-tides", name: "tide-table.pdf", contentType: "application/pdf")
  private let path = Routes.file(serverId: "account-a", fileId: "file-tides")

  /// An Open WebUI file, image or not, is fetched; an inline picture is
  /// shown from the chat; a picture with nothing to load opens the standard
  /// page; anything else with nothing to load is its name, as is an Open
  /// WebUI library item whatever it carries.
  func testEachFileHasOneWay() {
    let ways = [
      ChatFileDto(id: "file-tides", name: "tide-table.pdf", contentType: "application/pdf"),
      ChatFileDto(id: "file-heron", name: "heron.png", image: true, contentType: "image/png"),
      ChatFileDto(name: "heron.png", image: true, dataUrl: "data:image/png;base64,iVBORw0KGgo="),
      ChatFileDto(name: "gull.png", contentType: "image/png"),
      ChatFileDto(name: "harbour-notes.txt", contentType: "text/plain"),
      ChatFileDto(name: "ferry.pdf"),
      ChatFileDto(name: "Tide chart sketch", libraryKind: "canvas"),
      ChatFileDto(id: "kb-coast", name: "Coastal field guide", libraryKind: "collection"),
      ChatFileDto(
        name: "chart.png", contentType: "image/png", terminal: ChatFileTerminalDto(serverId: "box", path: "/srv/chart.png")),
    ].map(ChatFileWay.init)
    XCTAssertEqual(
      ways,
      [.server(id: "file-tides"), .server(id: "file-heron"),
       .inline(dataUrl: "data:image/png;base64,iVBORw0KGgo="), .standardPage, .nameOnly, .nameOnly,
       .nameOnly, .nameOnly, .terminal(serverId: "box", path: "/srv/chart.png", modelId: nil)])
  }

  /// A chip says the kind the file's type gives; its name's extension only
  /// when the type says nothing.
  func testAChipsKindIsItsTypesThenItsNames() {
    let kinds = [
      ChatFileDto(name: "scan.png", contentType: "application/pdf"),
      ChatFileDto(name: "notes.txt", contentType: "image/png"),
      ChatFileDto(name: "harbour.png", contentType: "application/octet-stream"),
      ChatFileDto(name: "harbour.png"),
      ChatFileDto(name: "shanty.m4a", contentType: nil),
      ChatFileDto(name: "archive.zip", contentType: "application/zip"),
    ].map(ChatFileWay.kind)
    XCTAssertEqual(kinds, [.document, .image, .image, .image, .audio, .file])
  }

  /// A library item's kind comes before its file type, and a kind the page
  /// does not know is still a library item, never a file.
  func testALibraryItemsKindComesBeforeItsType() {
    let pdf = { ChatFileDto(name: "notes.pdf", contentType: "application/pdf", libraryKind: $0) }
    XCTAssertEqual(ChatFileWay.kind(pdf("canvas")), .canvas)
    XCTAssertEqual(ChatFileWay.kind(pdf("folder")), .libraryItem)
  }

  /// A message with uploads beside a canvas, as the services send it: every
  /// file keeps its own way and kind, and the canvas is its name.
  func testUploadsBesideALibraryItemKeepTheirOwnWays() {
    let files = [
      ChatFileDto(id: "legacy-1", name: "old-brief.pdf"),
      ChatFileDto(id: "img-1", name: "image", image: true, contentType: "image/png"),
      ChatFileDto(name: "Tide chart sketch", libraryKind: "canvas"),
      ChatFileDto(id: "doc-1", name: "ferry.pdf"),
    ]
    XCTAssertEqual(
      files.map(ChatFileWay.init), [.server(id: "legacy-1"), .server(id: "img-1"), .nameOnly, .server(id: "doc-1")])
  }

  /// The account changed while the host could not tell the page (its
  /// session was down): the fetch for the old account is refused, and the
  /// next tap reads the account in use again.
  func testAfterARefusedFetchTheNextTapReadsTheAccountAgain() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.failure(RpcError(code: .notFound, debugMessage: "not the active server"))]
    let files = files()
    let refused = await files.open(report)
    XCTAssertEqual(refused, .failed)
    let other = Routes.file(serverId: "account-b", fileId: "file-tides")
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-b"))
    host.fetchAnswers[other] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let opened = await files.open(report)
    XCTAssertEqual(opened, .file(Data("tides".utf8), contentType: "application/pdf"))
    XCTAssertEqual(host.fetches.last?.path, other)
  }

  /// The bytes come from the account in use's route; that account is read
  /// once until another signs in.
  func testAFileComesFromTheAccountInUse() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()
    let opened = await files.open(report)
    XCTAssertEqual(opened, .file(Data("tides".utf8), contentType: "application/pdf"))
    XCTAssertEqual(host.fetches.map(\.path), [path])
    _ = await files.open(report)
    XCTAssertEqual(host.count(Methods.AccountsList.self), 1)

    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-b"))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    _ = await files.open(report)
    XCTAssertEqual(host.count(Methods.AccountsList.self), 2)
    XCTAssertEqual(host.fetches.last?.path, Routes.file(serverId: "account-b", fileId: "file-tides"))
  }

  /// A file with nothing to load sends nothing.
  func testAFileWithNothingToLoadAsksNothing() async {
    let opened = await files().open(ChatFileDto(name: "harbour-notes.txt", contentType: "text/plain"))
    XCTAssertNil(opened)
    XCTAssertTrue(host.calls.isEmpty)
    XCTAssertTrue(host.fetches.isEmpty)
  }

  /// A second tap on a file that arrives sends nothing. One on another file
  /// takes its place: the first then shows nothing, and leaves the newer.
  func testTheLastFileTappedOpens() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()
    host.hold(path: path)
    defer { host.unhold(path: path) }
    let first = Task { await files.open(report) }
    let held = await host.untilHeld(path: path)
    XCTAssertTrue(held)
    XCTAssertEqual(files.opening, .server(id: "file-tides"))
    // Later fetches are not held: one that should never go fails the test
    // rather than waiting. The first stays held until it is let go.
    host.unhold(path: path)
    let again = await files.open(report)
    XCTAssertNil(again)
    XCTAssertEqual(host.fetches.count, 1)

    answerTerminal(TerminalFileContent(name: "tides.html", contentType: "text/plain", text: "High water"))
    host.hold(Methods.TerminalRead.self)
    defer { host.unhold(Methods.TerminalRead.self) }
    let later = Task { await files.open(tides) }
    let laterHeld = await host.untilHeld(Methods.TerminalRead.self)
    XCTAssertTrue(laterHeld)
    host.release(path: path)
    let replaced = await first.value
    XCTAssertEqual(replaced, .ignored)
    XCTAssertEqual(files.opening, ChatFileWay(tides))

    // The first file again, with its first read long gone.
    let last = await files.open(report)
    XCTAssertEqual(last, .file(Data("tides".utf8), contentType: "application/pdf"))
    host.release(Methods.TerminalRead.self)
    let laterOpened = await later.value
    XCTAssertEqual(laterOpened, .ignored)
    XCTAssertNil(files.opening)
  }

  /// The bytes asked for while another chat shows, or another account signs
  /// in, are not shown; nor once the page left (its task is cancelled).
  func testAReplyAfterTheChatOrAccountChangedIsIgnored() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()
    defer { host.unhold(path: path) }

    /// Opens the report with its fetch held, does `meanwhile`, lets it go.
    func open(meanwhile: (Task<ChatFiles.Opened?, Never>) -> Void) async -> ChatFiles.Opened? {
      host.hold(path: path)
      let opening = Task { await files.open(report) }
      let held = await host.untilHeld(path: path)
      XCTAssertTrue(held)
      meanwhile(opening)
      host.release(path: path)
      return await opening.value
    }

    let otherChat = await open { _ in shown = ("lighthouse", 2) }
    XCTAssertEqual(otherChat, .ignored)
    let otherAccount = await open { _ in
      host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-a")), named: "accounts.changed")
    }
    XCTAssertEqual(otherAccount, .ignored)
    let ended = await open { _ in
      files.forget()
      XCTAssertNil(files.opening)
    }
    XCTAssertEqual(ended, .ignored)
    let left = await open { $0.cancel() }
    XCTAssertEqual(left, .ignored)
  }

  /// No account in use (LibreChat in charge, signed out): nothing is
  /// fetched. A refused fetch fails.
  func testNoAccountOrARefusalFails() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: nil))
    let files = files()
    let none = await files.open(report)
    XCTAssertEqual(none, .failed)
    XCTAssertTrue(host.fetches.isEmpty)

    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-a")), named: "accounts.changed")
    host.fetchAnswers[path] = [.failure(RpcError(code: .notFound, debugMessage: "gone"))]
    let refused = await files.open(report)
    XCTAssertEqual(refused, .failed)
  }
}
