import ConduitProtocol
import ConduitStrings
import ConduitTheme
import Foundation

/// What a screen needs of the in-app host: its calls, its events and where
/// the connection stands. `HostConnection` is one; a test gives a fake.
@MainActor
public protocol ScreenHostClient: AnyObject {
  var state: HostConnectionState { get }

  func call<M: ConduitMethod>(_ method: M.Type, _ params: M.Params) async throws -> M.Result

  /// Tells `handler` each event while the returned token is kept.
  func watch(_ handler: @escaping (HostConnectionEvent) -> Void) -> AnyObject

  /// Opens a session again after the host refused one.
  func reconnect()

  /// `GET path?query` on the host's byte routes: the whole answer, in
  /// memory, refused past `limit` bytes. Cancelling the calling task
  /// abandons it.
  func fetch(_ path: String, query: [String: String], limit: Int) async throws -> FetchedBytes
}

extension ScreenHostClient {
  func call<M: ConduitMethod>(_ method: M.Type) async throws -> M.Result
  where M.Params == EmptyParams {
    try await call(method, EmptyParams())
  }

  func fetch(_ path: String, query: [String: String] = [:]) async throws -> FetchedBytes {
    try await fetch(path, query: query, limit: FetchedBytes.defaultLimit)
  }
}

extension HostConnection: ScreenHostClient {
  public func watch(_ handler: @escaping (HostConnectionEvent) -> Void) -> AnyObject {
    observe(handler)
  }
}

/// The app's look and language as its settings give them: a screen follows
/// them rather than the system's, as the Flutter screens do.
public struct ScreenAppearance: Equatable, Sendable {
  public enum Style: Equatable, Sendable {
    /// Light or dark as the system is.
    case system
    case light
    case dark
  }

  public var paletteID: String?
  public var style: Style
  /// The app's language, or nil to follow the system's.
  public var languageTag: String?

  public init(paletteID: String? = nil, style: Style = .system, languageTag: String? = nil) {
    self.paletteID = paletteID
    self.style = style
    self.languageTag = languageTag
  }

  public init(_ preferences: AppPreferences) {
    let style: Style =
      switch preferences.themeMode {
      case .light: .light
      case .dark: .dark
      default: .system
      }
    self.init(
      paletteID: preferences.themePaletteId,
      style: style,
      languageTag: preferences.localeCode
    )
  }

  public var palette: ConduitPalette { ConduitPalette.named(paletteID) }

  public var strings: ConduitStrings { ConduitStrings(languageTag: languageTag) }
}

extension ConduitStrings {
  /// Whether the language the strings are in is written right to left: the
  /// screen lays out by the app's language, as Flutter does, not the
  /// system's.
  public var rightToLeft: Bool {
    Locale.Language(identifier: localization).characterDirection == .rightToLeft
  }
}
