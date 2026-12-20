import ConduitProtocol
import ConduitStrings
import Foundation

/// The core's Direct MCP content rules, copied for the page: what an item
/// inserts, where, and how much may go. The core's cases
/// (`packages/conduit_core/test/fixtures/direct_mcp_content/insertion.json`)
/// hold both to the same answers.
public enum McpInsertion {
  /// `kDirectMcpMaxInsertionBytes`, in UTF-8.
  public static let maxInsertionBytes = 256 * 1024
  /// `kDirectMcpMaxPromptArgumentValueBytes`, in UTF-8.
  public static let maxArgumentBytes = 16 * 1024

  /// `formatDirectMcpPromptInsertion`: the heading, then each message
  /// under its role, blank lines between.
  public static func prompt(
    heading: String, messages: [McpPromptMessage], role: (String) -> String
  ) -> String {
    ([heading] + messages.map { "\(role($0.role)):\n\($0.text)" }).joined(separator: "\n\n")
  }

  /// `formatDirectMcpResourceInsertion`.
  public static func resource(heading: String, text: String) -> String {
    "\(heading)\n\n\(text)"
  }

  /// A role's label: a role it does not know is the user's.
  public static func role(_ role: String, strings: ConduitStrings) -> String {
    switch role {
    case "system": return strings.directMcpContentRoleSystem
    case "assistant": return strings.directMcpContentRoleAssistant
    default: return strings.directMcpContentRoleUser
    }
  }

  /// `insertContentAtSelection`: `content` in place of the selection
  /// `start`…`end` of `text` (UTF-16 offsets), and the caret after it. A
  /// missing or negative end appends; ends past the text are clamped.
  public static func insert(
    _ content: String, into text: String, start: Int?, end: Int?
  ) -> (text: String, caret: Int) {
    let units = Array(text.utf16)
    var from = units.count
    var to = units.count
    if let start, let end, start >= 0, end >= 0 {
      from = min(start, units.count)
      to = min(end, units.count)
    }
    let before = String(decoding: units[..<from], as: UTF16.self)
    let after = String(decoding: units[(to < from ? from : to)...], as: UTF16.self)
    return (before + content + after, from + content.utf16.count)
  }

  /// `directMcpInsertionFitsComposer`.
  public static func fits(_ content: String, into text: String, start: Int?, end: Int?) -> Bool {
    insert(content, into: text, start: start, end: end).text.utf8.count <= maxInsertionBytes
  }

  /// `directMcpInsertionTooLarge`.
  public static func tooLarge(_ text: String) -> Bool { text.utf8.count > maxInsertionBytes }

  /// `directMcpArgumentValueTooLarge`.
  public static func argumentTooLarge(_ value: String) -> Bool { value.utf8.count > maxArgumentBytes }

  /// `filterDirectMcpPrompts`.
  public static func filter(_ prompts: [McpPromptSummary], _ query: String) -> [McpPromptSummary] {
    let needle = normalized(query)
    return prompts.filter { matches(needle, $0.displayName, $0.name, $0.description) }
  }

  /// `filterDirectMcpResources`.
  public static func filter(_ resources: [McpResourceSummary], _ query: String) -> [McpResourceSummary] {
    let needle = normalized(query)
    return resources.filter { matches(needle, $0.displayName, $0.uri, $0.description) }
  }

  private static func normalized(_ query: String) -> String {
    query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private static func matches(_ needle: String, _ fields: String...) -> Bool {
    needle.isEmpty || fields.contains { $0.lowercased().contains(needle) }
  }

  /// Where the person's caret was when the content sheet opened, in which
  /// chat's draft.
  public struct Place: Equatable, Sendable {
    public var chatId: String?
    public var start: Int
    public var end: Int

    public init(chatId: String?, start: Int, end: Int) {
      self.chatId = chatId
      self.start = start
      self.end = end
    }
  }

  public enum Outcome: Equatable, Sendable {
    /// The field's new text and where its caret goes.
    case insert(text: String, caret: Int)
    /// Another chat's draft shows now.
    case otherChat
    /// The field takes no typing now.
    case notTyping
    /// The draft with it would be over the limit.
    case tooLarge
  }

  /// What Insert does with `content` for the field opened at `place`: the
  /// standard page's rule, its selection put back on the text the field
  /// holds now and clamped.
  public static func outcome(
    _ content: String, at place: Place, chatId: String?, text: String, takesTyping: Bool
  ) -> Outcome {
    guard chatId == place.chatId else { return .otherChat }
    guard takesTyping else { return .notTyping }
    guard fits(content, into: text, start: place.start, end: place.end) else { return .tooLarge }
    let inserted = insert(content, into: text, start: place.start, end: place.end)
    return .insert(text: inserted.text, caret: inserted.caret)
  }
}

/// Why an MCP item could not be read, by the service's reason.
public enum McpLoadFailure: Equatable, Sendable {
  case changed
  case unsupported
  case tooLarge
  case failed
  /// The server is set to Always use Tailscale, which isn't on.
  case refused(AlwaysRefusal)

  public init(_ error: Error) {
    if let refusal = AlwaysRefusal(error) {
      self = .refused(refusal)
      return
    }
    switch (error as? RpcError)?.args["reason"] {
    case "changed": self = .changed
    case "unsupported": self = .unsupported
    case "tooLarge": self = .tooLarge
    default: self = .failed
    }
  }

  public func words(_ strings: ConduitStrings) -> String {
    switch self {
    case .changed: return strings.directMcpContentChanged
    case .unsupported: return strings.directMcpContentUnsupported
    case .tooLarge: return strings.directMcpContentTooLarge
    case .failed: return strings.directMcpContentRequestFailed
    case .refused(let refusal): return refusal.words(strings)
    }
  }
}

/// The native page's MCP Content: the person's enabled MCP servers, what
/// one offers, and an item read for its preview, over the app's host.
@MainActor
public final class McpContentModel {
  public enum Servers: Equatable, Sendable {
    case loading
    case failed
    case loaded([McpServerSummary])
  }

  public enum Content: Equatable, Sendable {
    case loading
    case failed
    case loaded(McpContent)
  }

  public enum Preview: Equatable, Sendable {
    case loading
    case failed(McpLoadFailure)
    case ready(String)
  }

  public private(set) var servers: Servers = .loading
  public private(set) var selected: String?
  public private(set) var content: Content = .loading
  /// Set with a `.failed` list of servers or content when Always refused it.
  public private(set) var loadRefusal: AlwaysRefusal?
  public var query = "" {
    didSet { onChange?() }
  }
  public var onChange: (() -> Void)?

  private let client: ScreenHostClient
  private let strings: ConduitStrings
  private var contentLoads = 0

  public init(client: ScreenHostClient, strings: ConduitStrings) {
    self.client = client
    self.strings = strings
  }

  public var server: McpServerSummary? {
    guard case .loaded(let all) = servers else { return nil }
    return all.first { $0.id == selected }
  }

  /// The enabled servers, then the first one's content.
  public func start() async {
    servers = .loading
    loadRefusal = nil
    onChange?()
    do {
      let list = try await client.call(Methods.McpList.self)
      let enabled = list.servers.filter(\.enabled)
      servers = .loaded(enabled)
      if let first = enabled.first {
        await select(first.id)
      } else {
        onChange?()
      }
    } catch {
      sheetLog.error("mcp-servers-failed")
      servers = .failed
      loadRefusal = AlwaysRefusal(error)
      onChange?()
    }
  }

  /// Shows what server `id` offers.
  public func select(_ id: String) async {
    selected = id
    await refresh()
  }

  public func refresh() async {
    guard let id = selected else { return }
    contentLoads += 1
    let load = contentLoads
    content = .loading
    onChange?()
    let answer: Content
    var refusal: AlwaysRefusal?
    do {
      answer = .loaded(try await client.call(Methods.McpContent.self, McpRef(id: id)))
    } catch {
      sheetLog.error("mcp-content-failed")
      answer = .failed
      refusal = AlwaysRefusal(error)
    }
    guard load == contentLoads else { return }
    content = answer
    loadRefusal = refusal
    onChange?()
  }

  /// The prompts and resources the search keeps.
  public var shown: (prompts: [McpPromptSummary], resources: [McpResourceSummary]) {
    guard case .loaded(let content) = content else { return ([], []) }
    return (McpInsertion.filter(content.prompts, query), McpInsertion.filter(content.resources, query))
  }

  /// Reads `prompt` with `arguments` for its preview, formatted as it
  /// inserts. Cancelling the task stops the wait; the reply is dropped.
  public func preview(_ prompt: McpPromptSummary, arguments: [String: String]) async -> Preview {
    guard case .loaded(let content) = content else { return .failed(.changed) }
    do {
      let answer = try await client.call(
        Methods.McpGetPrompt.self,
        McpGetPrompt(serverId: content.serverId, name: prompt.name, arguments: arguments))
      let text = McpInsertion.prompt(
        heading: strings.directMcpContentPromptHeading(
          serverName: content.serverName, promptName: prompt.displayName),
        messages: answer.messages
      ) { McpInsertion.role($0, strings: self.strings) }
      return McpInsertion.tooLarge(text) ? .failed(.tooLarge) : .ready(text)
    } catch {
      if error is CancellationError { return .failed(.failed) }
      sheetLog.error("mcp-prompt-failed")
      return .failed(McpLoadFailure(error))
    }
  }

  /// Reads `resource` for its preview, formatted as it inserts.
  public func preview(_ resource: McpResourceSummary) async -> Preview {
    guard case .loaded(let content) = content else { return .failed(.changed) }
    do {
      let answer = try await client.call(
        Methods.McpReadResource.self, McpReadResource(serverId: content.serverId, uri: resource.uri))
      let text = McpInsertion.resource(
        heading: strings.directMcpContentResourceHeading(
          serverName: content.serverName, resourceUri: resource.uri),
        text: answer.messages.map(\.text).joined())
      return McpInsertion.tooLarge(text) ? .failed(.tooLarge) : .ready(text)
    } catch {
      if error is CancellationError { return .failed(.failed) }
      sheetLog.error("mcp-resource-failed")
      return .failed(McpLoadFailure(error))
    }
  }

  /// What a prompt's arguments form says is wrong with `values`, by
  /// argument name; empty when it may go.
  public static func problems(
    _ prompt: McpPromptSummary, _ values: [String: String], strings: ConduitStrings
  ) -> [String: String] {
    var problems: [String: String] = [:]
    for argument in prompt.arguments {
      let value = values[argument.name] ?? ""
      if argument.required && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        problems[argument.name] = strings.requiredFieldHelper
      } else if McpInsertion.argumentTooLarge(value) {
        problems[argument.name] = strings.directMcpContentTooLarge
      }
    }
    return problems
  }

  /// What a prompt is sent with: the arguments given, none left empty.
  public static func arguments(_ values: [String: String]) -> [String: String] {
    values.filter { !$0.value.isEmpty }
  }
}
