import ConduitProtocol
import Foundation

/// What the chat page does with a message's file, from what the wire says
/// of it (`ChatFileDto`; the services decide which files have anything to
/// load).
enum ChatFileWay: Equatable {
  /// An image the chat holds inline: its picture, opened in Quick Look. It
  /// has no id: the picture itself says which one it is.
  case inline(dataUrl: String)
  /// A file an Open WebUI server holds: fetched through the host for the
  /// account in use, opened in Quick Look.
  case server(id: String)
  /// A file the model showed from a terminal: read through the terminal it
  /// names, opened in Quick Look. A picture is its name too. The page of a
  /// PDF is left out: it is the same file at another one. The model is not:
  /// a terminal made per model has another file at the same path for each.
  case terminal(serverId: String, path: String, modelId: String?)
  /// A picture with nothing to load it by (LibreChat keeps its own; a
  /// Hermes one is its name): the standard page draws what it can.
  case standardPage
  /// Its name alone: a Hermes file, a LibreChat or Direct document, an Open
  /// WebUI library item. Flutter's page draws these as a card with no tap.
  case nameOnly

  init(_ file: ChatFileDto) {
    if file.libraryKind != nil {
      self = .nameOnly
    } else if let terminal = file.terminal {
      self = .terminal(serverId: terminal.serverId, path: terminal.path, modelId: terminal.modelId)
    } else if file.image, let dataUrl = file.dataUrl, dataUrl.hasPrefix("data:") {
      self = .inline(dataUrl: dataUrl)
    } else if let id = file.id, !id.isEmpty {
      self = .server(id: id)
    } else if file.image || file.contentType?.lowercased().hasPrefix("image/") == true {
      self = .standardPage
    } else {
      self = .nameOnly
    }
  }

  /// The symbol a file's chip shows, and the words it says after its name.
  enum Kind: Equatable {
    case image, audio, document, file
    /// An Open WebUI library item, by its `libraryKind`; one this page does
    /// not know is `libraryItem`. These say nothing after their name.
    case canvas, artifact, chat, collection, libraryItem
  }

  /// A library item's kind; else from its type, and from its name's
  /// extension only when the type says nothing (none, or the generic
  /// `application/octet-stream`).
  static func kind(_ file: ChatFileDto) -> Kind {
    if let library = file.libraryKind {
      switch library {
      case "canvas": return .canvas
      case "artifact": return .artifact
      case "chat": return .chat
      case "collection": return .collection
      default: return .libraryItem
      }
    }
    if file.image { return .image }
    let type = file.contentType?.lowercased() ?? ""
    if !type.isEmpty, type != "application/octet-stream" {
      if type.hasPrefix("image/") { return .image }
      if type.hasPrefix("audio/") { return .audio }
      if type.hasPrefix("text/") || type == "application/pdf" || type.contains("officedocument") || type.contains("msword") {
        return .document
      }
      return .file
    }
    switch (file.name as NSString).pathExtension.lowercased() {
    case "png", "jpg", "jpeg", "gif", "webp", "heic": return .image
    case "mp3", "m4a", "wav", "flac", "aac", "ogg": return .audio
    case "pdf", "txt", "md", "csv", "doc", "docx", "rtf", "pages", "xls", "xlsx", "ppt", "pptx": return .document
    default: return .file
    }
  }
}

/// Opens a message's file held by a server, through the host's byte route
/// for the account in use, or by a terminal, through `terminal.*`: its
/// bytes, for the chat, answer and account the page shows. One at a time, and
/// the last tap wins: the file it replaces shows and says nothing.
@MainActor
final class ChatFiles {
  enum Opened: Equatable {
    /// The bytes, held in memory only, with the type the host gave. `name`
    /// is what a terminal's file is shown under; nil is the file's own.
    case file(Data, contentType: String, name: String? = nil)
    /// Text, or a page or a drawing: to show as written, never drawn.
    case words(Data)
    /// The host refused or failed (another account's file, gone, too large,
    /// offline), or no account is in use.
    case failed
    /// Asked for a chat or account the page no longer shows, before a later
    /// tap, or cancelled (the page left): nothing is shown or said.
    case ignored
  }

  private let client: ScreenHostClient
  /// The chat the page shows and its counter (`TranscriptModel`'s `chatId`
  /// and `conversation`): a reply once another opened is not shown.
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// The account in use, read once per account change.
  private var account: (changes: Int, id: String)?
  /// The file being fetched.
  private(set) var opening: ChatFileWay?
  /// Which tap that is: another one, also on the same file, is another.
  private var taps = 0
  /// `opening` changed.
  var onChange: (() -> Void)?

  init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  /// Ends the last tap: its file shows and says nothing, and a tap on the
  /// same file fetches it anew.
  func forget() {
    taps += 1
    guard opening != nil else { return }
    opening = nil
    onChange?()
  }

  /// Nil when nothing was sent: no file to fetch, or it is arriving.
  func open(_ file: ChatFileDto) async -> Opened? {
    let way = ChatFileWay(file)
    guard opening != way else { return nil }
    switch way {
    case .server, .terminal: break
    case .inline, .standardPage, .nameOnly: return nil
    }
    let conversation = current().conversation
    let changes = accounts.count
    taps += 1
    let tap = taps
    opening = way
    onChange?()
    defer {
      if tap == taps {
        opening = nil
        onChange?()
      }
    }
    func still() -> Bool {
      !Task.isCancelled && tap == taps && current().conversation == conversation
        && accounts.count == changes
    }
    if case .terminal(let serverId, let path, let modelId) = way {
      let read = await readTerminal(serverId, path, modelId: modelId, name: file.name, still: still)
      return still() ? read : .ignored
    }
    guard case .server(let id) = way else { return nil }
    do {
      let accountId: String?
      if let account, account.changes == changes {
        accountId = account.id
      } else {
        accountId = try await client.call(Methods.AccountsList.self).activeAccountId
        guard still() else { return .ignored }
        if let accountId { account = (changes, accountId) }
      }
      guard let accountId else { return .failed }
      let bytes = try await client.fetch(Routes.file(serverId: accountId, fileId: id))
      guard still() else { return .ignored }
      return Self.held(file.name, bytes.body, contentType: bytes.contentType)
    } catch {
      guard still() else { return .ignored }
      // Refused, perhaps for an account no longer in use: the host does not
      // repeat an account change the page missed while its session was
      // down, so the next tap reads the account in use again.
      account = nil
      return .failed
    }
  }

  /// A picture the chat holds itself, read from `dataUrl`: often only that
  /// says its type.
  static func inline(_ file: ChatFileDto, _ data: Data, dataUrl: String) -> Opened {
    let address = String(dataUrl.dropFirst("data:".count).prefix { $0 != ";" && $0 != "," })
    let own = file.contentType ?? ""
    let unsaid = ["", "application/octet-stream"].contains(own.lowercased())
    return held(file.name, data, contentType: unsaid ? address : own)
  }

  private static func held(_ name: String, _ data: Data, contentType: String) -> Opened {
    switch PreviewName.held(name, contentType: contentType) {
    case .words: .words(data)
    case .file: .file(data, contentType: contentType)
    case .not: .failed
    }
  }

  /// The host finds the terminal among the account's own and refuses any
  /// other name; which one is selected does not matter, and stays.
  private func readTerminal(
    _ serverId: String, _ path: String, modelId: String?, name: String, still: () -> Bool
  ) async -> Opened {
    // Its own task, which the tap's end does not cancel: the host attaches
    // all the same, and only the answer has the handle to let go.
    let attach = TerminalAttach(serverId: serverId, scopeId: current().chatId ?? "", modelId: modelId)
    let attaching = Task { [client] in try await client.call(Methods.TerminalAttach.self, attach).handle }
    guard let handle = try? await attaching.value else { return .failed }
    let read = still() ? try? await client.call(Methods.TerminalRead.self, TerminalPath(handle: handle, path: path)) : nil
    // Held only for this one read. Not part of the answer, so not waited for.
    Task { [client] in _ = try? await client.call(Methods.TerminalDetach.self, TerminalHandleRef(handle: handle)) }
    guard let read else { return .failed }
    if let text = read.text { return .words(Data(text.utf8)) }
    guard let data = read.base64.flatMap({ Data(base64Encoded: $0) }) else { return .failed }
    switch PreviewName.shown(name, contentType: read.contentType) {
    case .words: return .words(data)
    case .file(let name): return .file(data, contentType: read.contentType, name: name)
    case .not: return .failed
    }
  }
}
