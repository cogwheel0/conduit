import Foundation

/// Where a Hermes question card puts its title, prompt and hint: above the
/// scrolling window, or in it with what the question holds. Decided from
/// sizes alone, measured the same whichever layout is current, so the same
/// sizes always give the same answer and a layout pass cannot flip it back
/// and forth.
enum HermesQuestionLayout {
  /// True when the title, prompt and hint scroll in the window: they need
  /// `outside` points above it, the question's first part (the secure field,
  /// or a form's first question with its first choice; nothing for an MCP
  /// set-up) needs `must` points whole in it, and together they need more
  /// than the `room` the card has above its buttons. Nil when there is
  /// nothing to decide: no room yet, or nothing to place.
  static func inWindow(room: Double, outside: Double, must: Double) -> Bool? {
    guard room > 0, outside + must > 0 else { return nil }
    return outside + must > room + 0.5
  }
}
