import ConduitProtocol
import Foundation

/// Whether the bar's temporary chat switch is locked (the core's
/// `chatTemporarySwitchLocked`, held to `chat_page/bar_actions.json`'s
/// `temporaryLocked`): the chat shows messages and is not settled, so its
/// first send has read the switch already. A chat is settled once it
/// exists: any chat while the switch is on, else one whose id is not a
/// `local:` placeholder.
public func chatTemporarySwitchLocked(chatId: String?, hasMessages: Bool, temporary: Bool) -> Bool {
  let settled = chatId.map { temporary || !$0.hasPrefix("local:") } ?? false
  return hasMessages && !settled
}

/// The bar's temporary chat switch, set for the app's open chat as the
/// app's bar sets it (`composer.setTemporary`). One call at a time.
@MainActor
public final class ChatTemporarySwitch {
  private let client: ScreenHostClient
  /// A call is out: another tap sends nothing.
  public private(set) var setting = false

  public init(client: ScreenHostClient) { self.client = client }

  /// Turns the switch `on`: nothing is sent while it is `locked` or a call
  /// is out. True once it was set and `stillShown` (the conversation tapped
  /// in still shows); a refusal (`conflict`: locked, or no switch offered
  /// any more) throws and changes nothing.
  public func set(_ on: Bool, locked: Bool, stillShown: () -> Bool) async throws -> Bool {
    guard !locked, !setting else { return false }
    setting = true
    defer { setting = false }
    _ = try await client.call(Methods.ComposerSetTemporary.self, ComposerTemporary(on: on))
    return stillShown()
  }
}
