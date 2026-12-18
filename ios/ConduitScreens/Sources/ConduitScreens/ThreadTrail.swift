/// The way back from sub-agent chats that reports' Threads opened: a step
/// for each Thread, back to the chat the first was opened from. Each step
/// keeps the chat it came from, the row at the top of that chat's list then,
/// where the list lands again, and the rows open then, open again. The page keeps it; the host never hears
/// of it, and decides only which chat shows.
public struct ThreadTrail: Equatable, Sendable {
  public struct Step: Equatable, Sendable {
    public var from: String
    public var to: String
    public var topRow: String?
    public var open: Set<String>

    public init(from: String, to: String, topRow: String?, open: Set<String> = []) {
      self.from = from
      self.to = to
      self.topRow = topRow
      self.open = open
    }
  }

  private var steps: [Step] = []
  /// A Thread whose chat has not shown yet: it joins the trail once it does,
  /// so a slow or failed open leaves Back as it was.
  private var pending: Step?
  /// Back was pressed on the last step: it stays until the chat it goes to
  /// shows, so a cancelled or failed open keeps its Back.
  private var returning = false

  public init() {}

  /// Thread opened `chat` from the chat `from`, whose list had `topRow` at
  /// its top.
  public mutating func opened(_ chat: String, from: String, topRow: String?, open: Set<String> = []) {
    pending = Step(from: from, to: chat, topRow: topRow, open: open)
  }

  /// The page shows `chatId` now.
  public mutating func shows(_ chatId: String?) {
    if let step = pending {
      switch chatId {
      case step.to:
        if steps.last?.to != step.from { steps = [] }
        steps.append(step)
        pending = nil
        returning = false
        return
      // Still on its way: the trail as it was meanwhile.
      case step.from: break
      default: pending = nil
      }
    }
    guard let last = steps.last else { return }
    switch chatId {
    // Still on the opened chat: Back not pressed, or its open did not go.
    case last.to: return
    // Back went through, or Thread's chat has not arrived yet.
    case last.from where returning:
      steps.removeLast()
      returning = false
    case last.from: return
    // Another chat from the sidebar, or a new chat: no way back.
    default:
      steps = []
      returning = false
    }
  }

  /// Whether the page offers Back while it shows `chatId`.
  public func backShows(on chatId: String?) -> Bool { chatId != nil && steps.last?.to == chatId }

  /// Back: the step to go back by, kept until its chat shows ([shows]).
  public mutating func back() -> Step? {
    guard let last = steps.last else { return nil }
    returning = true
    return last
  }
}
