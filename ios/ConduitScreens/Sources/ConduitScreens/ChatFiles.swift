import ConduitProtocol
import Foundation

extension MessageBlockDto {
  /// The files the page draws: a terminal's is left out while the page
  /// cannot open one.
  var drawnFiles: [ChatFileDto] { (files ?? []).filter { $0.terminal == nil } }
}

/// What the chat page does with a message's file, from what the wire says
/// of it (`ChatFileDto`; the services decide which files have anything to
/// load).
enum ChatFileWay: Equatable {
  /// An image the chat holds inline: its picture, opened in Quick Look.
  case inline
  /// A file an Open WebUI server holds: fetched through the host for the
  /// account in use, opened in Quick Look.
  case server(id: String)
  /// A picture with nothing to load it by (LibreChat keeps its own; a
  /// Hermes one is its name): the standard page draws what it can.
  case standardPage
  /// Its name alone: a Hermes file, a LibreChat or Direct document, an Open
  /// WebUI library item. Flutter's page draws these as a card with no tap.
  case nameOnly

  init(_ file: ChatFileDto) {
    if file.libraryKind != nil {
      self = .nameOnly
    } else if file.image, file.dataUrl?.hasPrefix("data:") == true {
      self = .inline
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

/// Opens a message's file held by a server: its bytes, through the host's
/// byte route for the account in use, for the chat and account the page
/// shows. One at a time: a tap while one arrives sends nothing.
@MainActor
final class ChatFiles {
  enum Opened: Equatable {
    /// The bytes, held in memory only, with the type the host gave.
    case file(Data, contentType: String)
    /// The host refused or failed (another account's file, gone, too large,
    /// offline), or no account is in use.
    case failed
    /// Asked for a chat or account the page no longer shows, or cancelled
    /// (the page left): nothing is shown or said.
    case ignored
  }

  private let client: ScreenHostClient
  /// The chat the page shows and its counter (`TranscriptModel`'s `chatId`
  /// and `conversation`): a reply once another opened is not shown.
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// The account in use, read once per account change.
  private var account: (changes: Int, id: String)?
  /// The id of the file being fetched.
  private(set) var opening: String?
  /// `opening` changed.
  var onChange: (() -> Void)?

  init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  /// Nil when nothing was sent: not a server's file, or one is arriving.
  func open(_ file: ChatFileDto) async -> Opened? {
    guard case .server(let id) = ChatFileWay(file), opening == nil else { return nil }
    let conversation = current().conversation
    let changes = accounts.count
    opening = id
    onChange?()
    defer {
      opening = nil
      onChange?()
    }
    func still() -> Bool {
      !Task.isCancelled && current().conversation == conversation && accounts.count == changes
    }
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
      return .file(bytes.body, contentType: bytes.contentType)
    } catch {
      guard still() else { return .ignored }
      // Refused, perhaps for an account no longer in use: the host does not
      // repeat an account change the page missed while its session was
      // down, so the next tap reads the account in use again.
      account = nil
      return .failed
    }
  }
}
