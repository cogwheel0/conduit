import ConduitProtocol
import Foundation

/// What the person has filled in on an MCP server's form, and what Submit
/// sends from it: the core's `OpenWebUiElicitationDraft`, copied because the
/// rows follow every tap and keystroke, and held to it by the core's own
/// cases (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`).
/// Nothing here checks a value: Submit always sends, and the services name
/// the first field that fails.
struct ElicitationDraft: Equatable {
  let fields: [ChatElicitationFieldDto]
  private var texts: [String: String] = [:]
  /// Text fields typed in, written by the date picker, or given a default.
  private var written: Set<String> = []
  private var booleans: [String: Bool] = [:]
  private var picked: [String: [Int]] = [:]

  init(_ fields: [ChatElicitationFieldDto]) {
    self.fields = fields
    for field in fields {
      switch field.kind {
      case .text:
        if let value = field.defaultText {
          texts[field.name] = value
          written.insert(field.name)
        }
      case .number:
        if let value = field.defaultText { texts[field.name] = value }
      case .boolean:
        if let value = field.defaultBoolean { booleans[field.name] = value }
      case .choice, .choices:
        if !field.defaultChoices.isEmpty { picked[field.name] = field.defaultChoices }
      case .unknown:
        break
      }
    }
  }

  /// A text or number field's words.
  func text(_ name: String) -> String { texts[name] ?? "" }

  /// Whether a text field holds anything to send, emptied words included.
  func isWritten(_ name: String) -> Bool { written.contains(name) }

  mutating func type(_ name: String, _ text: String) {
    texts[name] = text
    written.insert(name)
  }

  /// The field let go as if never set (a date's Clear).
  mutating func clear(_ name: String) {
    texts[name] = nil
    written.remove(name)
    booleans[name] = nil
    picked[name] = nil
  }

  /// A Yes-or-No field's answer; nil until one is picked.
  func boolean(_ name: String) -> Bool? { booleans[name] }

  /// Picks `value`; picked again, the field is unset.
  mutating func pickBoolean(_ name: String, _ value: Bool) {
    booleans[name] = booleans[name] == value ? nil : value
  }

  /// A choice field's picked option indices, in order.
  func choices(_ name: String) -> [Int] { picked[name] ?? [] }

  /// Picks option `index`: the one choice of a list (picked again, the field
  /// is unset), or one more of several (picked again, let go).
  mutating func pick(_ name: String, _ index: Int) {
    guard let field = fields.first(where: { $0.name == name }), field.options.indices.contains(index) else { return }
    switch field.kind {
    case .choice:
      picked[name] = picked[name] == [index] ? nil : [index]
    case .choices:
      var now = picked[name] ?? []
      if let at = now.firstIndex(of: index) {
        now.remove(at: at)
      } else {
        now.append(index)
        now.sort()
      }
      picked[name] = now
    default:
      break
    }
  }

  /// What an accept sends, field by field: a field never set is left out;
  /// words typed, written or given a default go as they read, emptied too;
  /// an emptied number is left out; a list whose every choice was let go
  /// goes empty.
  var values: [ChatElicitationValueDto] {
    fields.compactMap { field in
      switch field.kind {
      case .text, .number:
        let words = text(field.name)
        guard !words.isEmpty || (field.kind == .text && written.contains(field.name)) else { return nil }
        return ChatElicitationValueDto(name: field.name, text: words)
      case .boolean:
        return booleans[field.name].map { ChatElicitationValueDto(name: field.name, boolean: $0) }
      case .choice:
        guard let chosen = picked[field.name], !chosen.isEmpty else { return nil }
        return ChatElicitationValueDto(name: field.name, choices: chosen)
      case .choices:
        return picked[field.name].map { ChatElicitationValueDto(name: field.name, choices: $0) }
      case .unknown:
        return nil
      }
    }
  }
}

/// A date or date-time field's value between the native date picker and
/// the wire, as the core's check reads it (the shared cases' `dates` and
/// `defaults`): a date as `YYYY-MM-DD`, a date-time as RFC 3339 with seconds
/// and the device's offset (`Z` when it is zero). The picker shows minutes,
/// so seconds go as `00`. Digits are always ASCII and the calendar always
/// Gregorian, whatever the device's own; nothing locale-formatted is sent.
enum ElicitationDates {
  /// What the picker writes for `date`, shown in `zone`.
  static func wire(_ date: Date, _ format: ChatElicitationFormat, in zone: TimeZone) -> String? {
    let parts = calendar(zone).dateComponents([.year, .month, .day, .hour, .minute], from: date)
    guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
    let dayText = "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))"
    switch format {
    case .date:
      return dayText
    case .dateTime:
      guard let hour = parts.hour, let minute = parts.minute else { return nil }
      let offset = zone.secondsFromGMT(for: date) / 60
      let zoneText =
        offset == 0
        ? "Z" : "\(offset < 0 ? "-" : "+")\(padded(abs(offset) / 60, 2)):\(padded(abs(offset) % 60, 2))"
      return "\(dayText)T\(padded(hour, 2)):\(padded(minute, 2)):00\(zoneText)"
    default:
      return nil
    }
  }

  /// The moment a server's `text` names, for the picker to show in `zone`
  /// (a date is its midnight there); nil when the core's check would refuse
  /// it, and the card then shows it as written.
  static func parse(_ text: String, _ format: ChatElicitationFormat, in zone: TimeZone) -> Date? {
    let chars = Array(text.uppercased())
    switch format {
    case .date:
      guard chars.count == 10, let (year, month, day) = dayParts(chars) else { return nil }
      return moment(year, month, day, 0, 0, 0, in: zone)
    case .dateTime:
      guard chars.count >= 20, let (year, month, day) = dayParts(chars), chars[10] == "T", chars[13] == ":",
        chars[16] == ":", let hour = number(chars[11..<13]), let minute = number(chars[14..<16]),
        let second = number(chars[17..<19]), hour <= 23, minute <= 59, second <= 59
      else { return nil }
      var rest = chars[19...]
      if rest.first == "." {
        let fraction = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
        guard !fraction.isEmpty else { return nil }
        rest = rest.dropFirst(1 + fraction.count)
      }
      let offset: Int
      if rest.elementsEqual(["Z"]) {
        offset = 0
      } else {
        guard rest.count == 6, let sign = rest.first, sign == "+" || sign == "-",
          rest[rest.startIndex + 3] == ":",
          let hours = number(rest[rest.startIndex + 1..<rest.startIndex + 3]),
          let minutes = number(rest[rest.startIndex + 4..<rest.startIndex + 6]), hours <= 23, minutes <= 59
        else { return nil }
        offset = (sign == "-" ? -1 : 1) * (hours * 60 + minutes)
      }
      guard let written = TimeZone(secondsFromGMT: offset * 60) else { return nil }
      return moment(year, month, day, hour, minute, second, in: written)
    default:
      return nil
    }
  }

  static func calendar(_ zone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
  }

  private static func padded(_ value: Int, _ width: Int) -> String {
    let digits = String(value)
    return String(repeating: "0", count: max(0, width - digits.count)) + digits
  }

  private static func number(_ chars: ArraySlice<Character>) -> Int? {
    guard !chars.isEmpty, chars.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return Int(String(chars))
  }

  private static func dayParts(_ chars: [Character]) -> (Int, Int, Int)? {
    guard chars.count >= 10, chars[4] == "-", chars[7] == "-", let year = number(chars[0..<4]),
      let month = number(chars[5..<7]), let day = number(chars[8..<10])
    else { return nil }
    return (year, month, day)
  }

  /// The moment, when the day exists (a calendar rolls 30 February into
  /// March; the core's check does not).
  private static func moment(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int, in zone: TimeZone
  ) -> Date? {
    let calendar = calendar(zone)
    guard
      let date = calendar.date(
        from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    else { return nil }
    let back = calendar.dateComponents([.era, .year, .month, .day], from: date)
    return back.era == 1 && back.year == year && back.month == month && back.day == day ? date : nil
  }
}
