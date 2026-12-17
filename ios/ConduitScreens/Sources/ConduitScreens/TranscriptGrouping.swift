import Foundation


/// The core's grouped-response rule (`resolveAssistantGrouping` in
/// `packages/conduit_core/lib/features/chat/views/transcript_rows.dart`),
/// mirrored for the measuring transcript and held to the core's cases
/// (`test/fixtures/transcript/row_layout.json`): which answer rows name
/// their model, which own the action bar, and which may show follow-ups
/// (`transcriptRowLayouts`).
public enum TranscriptGrouping {
  public struct Row: Equatable, Sendable {
    public var isUser: Bool
    /// A user or assistant row: only those count as a row below an answer.
    public var isResponse: Bool
    /// Draws no response of its own (an archived variant, a restored
    /// decision card): neither breaks a group nor owns its bar.
    public var isSkipped: Bool
    public var hasVersions: Bool
    public var displayModelName: String?
    /// A user message, which takes no follow-ups: also one the server wrote,
    /// which is no turn of the person's (`isUser` false, skipped).
    public var isQuestion: Bool

    public init(
      isUser: Bool, isResponse: Bool = true, isSkipped: Bool = false, hasVersions: Bool = false,
      displayModelName: String?, isQuestion: Bool? = nil
    ) {
      self.isUser = isUser
      self.isQuestion = isQuestion ?? isUser
      self.isResponse = isResponse || isUser
      self.isSkipped = isSkipped
      self.hasVersions = hasVersions
      self.displayModelName = displayModelName
    }
  }

  public struct Placement: Equatable, Sendable {
    public var header: Bool
    public var bar: Bool
    /// The rows the bar acts on; empty for user and skipped rows.
    public var group: [Int]
    /// Not the user's, with no user or assistant row below it.
    public var followUps: Bool

    public init(header: Bool, bar: Bool, group: [Int], followUps: Bool = false) {
      self.header = header
      self.bar = bar
      self.group = group
      self.followUps = followUps
    }
  }

  /// A null or blank name never groups: unknown identity is no evidence of
  /// a shared speaker.
  static func continues(_ open: String?, _ name: String?) -> Bool {
    let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
    let open = open?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let name, !name.isEmpty, let open, !open.isEmpty else { return false }
    return name == open
  }

  public static func resolve(_ rows: [Row], followsUnloadedRows: Bool = false) -> [Placement] {
    var openGroup: String?
    var lastAnnounced: String?
    if followsUnloadedRows {
      lastAnnounced = rows.first { !$0.isUser && !$0.isSkipped }?.displayModelName
    }
    var openAction: [Int] = []
    var groups = Array(repeating: [Int](), count: rows.count)
    var header = Array(repeating: false, count: rows.count)
    var bar = Array(repeating: false, count: rows.count)
    func close() {
      guard let lastMember = openAction.last else { return }
      for index in openAction { groups[index] = openAction }
      bar[lastMember] = true
      openAction = []
    }
    for (index, row) in rows.enumerated() {
      if row.isUser {
        close()
        openGroup = nil
        continue
      }
      if row.isSkipped { continue }
      let continuesGroup = continues(openGroup, row.displayModelName)
      header[index] = !continuesGroup && !continues(lastAnnounced, row.displayModelName)
      if header[index] { lastAnnounced = row.displayModelName }
      // A versioned row can show another model's version, which this pass
      // cannot see, so the next answer announces itself.
      if row.hasVersions { lastAnnounced = nil }
      openGroup = row.displayModelName
      if !continuesGroup || row.hasVersions { close() }
      openAction.append(index)
      if row.hasVersions { close() }
    }
    close()
    var responseBelow = false
    var followUps = Array(repeating: false, count: rows.count)
    for index in rows.indices.reversed() {
      followUps[index] = !rows[index].isQuestion && !responseBelow
      if rows[index].isResponse { responseBelow = true }
    }
    return rows.indices.map {
      Placement(header: header[$0], bar: bar[$0], group: groups[$0], followUps: followUps[$0])
    }
  }
}
