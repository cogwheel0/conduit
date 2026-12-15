import ConduitProtocol
import Foundation

/// What the person gave a Hermes clarify form's question: the choices
/// picked, in the order picked, their own words as typed, and whether they
/// skipped it. The core's `HermesClarifyDraft`, copied because Send follows
/// every tap and keystroke, and held to it by the core's own cases
/// (`packages/conduit_core/test/fixtures/hermes_clarify_answers.json`).
struct HermesClarifyDraft: Equatable {
  var choices: [String] = []
  var text = ""
  var skipped = false

  /// What Hermes takes for the question: the bare choice or the words
  /// trimmed, a JSON array string of both for a multi-select question, nil
  /// when skipped or empty.
  func answer(multiSelect: Bool) -> String? {
    if skipped { return nil }
    let typed = text.trimmingCharacters(in: Self.whitespace)
    if multiSelect {
      let values = choices.map(Self.bare) + (typed.isEmpty ? [] : [typed])
      guard !values.isEmpty else { return nil }
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      return (try? encoder.encode(values)).flatMap { String(data: $0, encoding: .utf8) }
    }
    if let first = choices.first { return Self.bare(first) }
    return typed.isEmpty ? nil : typed
  }

  /// Answered, or skipped on purpose.
  func settles(multiSelect: Bool) -> Bool { skipped || answer(multiSelect: multiSelect) != nil }

  /// `choice` without the "(Recommended)" label Hermes adds to one.
  static func bare(_ choice: String) -> String {
    let trimmed = choice.trimmingCharacters(in: Self.whitespace)
    let label = "(Recommended)"
    guard trimmed.lowercased().hasSuffix(label.lowercased()) else { return trimmed }
    return String(trimmed.dropLast(label.count)).trimmingCharacters(in: Self.whitespace)
  }

  /// What Dart's `String.trim()` takes off, exactly: Unicode's White_Space
  /// and the byte-order mark. Foundation's `.whitespacesAndNewlines` lacks
  /// U+FEFF and adds U+200B.
  static let whitespace: CharacterSet = {
    var set = CharacterSet(charactersIn: "\u{9}\u{A}\u{B}\u{C}\u{D}\u{20}\u{85}\u{A0}\u{1680}")
    set.insert(charactersIn: Unicode.Scalar(0x2000)!...Unicode.Scalar(0x200A)!)
    set.insert(charactersIn: "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
    return set
  }()

  /// What the form sends: one answer per question still open, in order (nil
  /// for a skipped or empty one). Locked questions are left out, so their
  /// lock stands.
  static func answers(
    _ questions: [ChatApprovalModel.ClarifyQuestion], _ drafts: [String: HermesClarifyDraft]
  ) -> [HermesClarifyAnswer] {
    questions.filter { !$0.locked }.map {
      HermesClarifyAnswer(questionId: $0.id, answer: (drafts[$0.id] ?? Self()).answer(multiSelect: $0.multiSelect))
    }
  }

  /// The form may be sent: some question is open, and every open one is
  /// answered or skipped.
  static func ready(_ questions: [ChatApprovalModel.ClarifyQuestion], _ drafts: [String: HermesClarifyDraft]) -> Bool {
    let open = questions.filter { !$0.locked }
    return !open.isEmpty && open.allSatisfy { (drafts[$0.id] ?? Self()).settles(multiSelect: $0.multiSelect) }
  }
}
