import Foundation

/// One string of a localization, as the generator writes it from the ARB
/// files: what a `.strings` or `.stringsdict` entry would hold.
public enum StringTableEntry: Sendable {
  /// Text shown as written: no format is applied.
  case text(String)
  /// A positional format (`%1$@`, `%2$ld`, `%%`).
  case format(String)
  /// A format with plural variables: each `%N$#@name@` becomes the case of
  /// variable `name` for argument N's count, then the whole is formatted.
  case plural(String, [PluralVariable])
}

/// One plural of a message, as a `.stringsdict` variable has it.
public struct PluralVariable: Sendable {
  public let name: String
  /// The argument holding the count, from 1.
  public let argument: Int
  /// Formats by category; `other` is always there.
  public let cases: [PluralCategory: String]

  public init(name: String, argument: Int, cases: [PluralCategory: String]) {
    self.name = name
    self.argument = argument
    self.cases = cases
  }
}

public enum PluralCategory: Sendable, CaseIterable {
  case zero, one, two, few, many, other
}

/// CLDR's plural rules for whole numbers, for the app's languages: the
/// category Foundation picks from a `.stringsdict` for a count.
public enum PluralRule: Sendable, CaseIterable {
  /// en, de, nl: 1 is `one`.
  case oneOther
  /// es, it: 1 is `one`; a multiple of a million is `many`.
  case oneManyOther
  /// fr: 0 and 1 are `one`; a multiple of a million is `many`.
  case french
  /// cs, sk: 1 is `one`; 2 to 4 are `few`.
  case czech
  case polish
  case russian
  /// ja, ko, zh.
  case otherOnly

  public func category(_ count: Int) -> PluralCategory {
    let n = count.magnitude
    let mod10 = n % 10
    let mod100 = n % 100
    let million = n != 0 && n % 1_000_000 == 0
    switch self {
    case .oneOther:
      return n == 1 ? .one : .other
    case .oneManyOther:
      return n == 1 ? .one : million ? .many : .other
    case .french:
      return n <= 1 ? .one : million ? .many : .other
    case .czech:
      return n == 1 ? .one : (2...4).contains(n) ? .few : .other
    case .polish:
      if n == 1 { return .one }
      if (2...4).contains(mod10) && !(12...14).contains(mod100) { return .few }
      return .many
    case .russian:
      if mod10 == 1 && mod100 != 11 { return .one }
      if (2...4).contains(mod10) && !(12...14).contains(mod100) { return .few }
      return .many
    case .otherOnly:
      return .other
    }
  }

  /// The case of `cases` for `count`: `zero` for 0 in any language when the
  /// message has one, as a `.stringsdict` does, and `other` for a category
  /// the message lacks.
  public func pick(_ count: Int, from cases: [PluralCategory: String]) -> String {
    if count == 0, let zero = cases[.zero] { return zero }
    return cases[category(count)] ?? cases[.other] ?? ""
  }
}

/// The strings of one localization, which the generated tables hold.
///
/// The localization is chosen here: the app's language can be set apart from
/// the system's.
public struct StringTable: Sendable {
  /// The localization chosen, such as `pl` or `zh-Hant`.
  public let localization: String
  private let rule: PluralRule
  private let entries: [String: StringTableEntry]
  private let locale: Locale

  /// The table for the first of `preferredLanguages` (BCP-47 tags) there is
  /// one for, else English. `table` gives a localization's plural rule and
  /// strings.
  public init(
    localizations: [String],
    preferredLanguages: [String],
    table: (String) -> (rule: PluralRule, entries: [String: StringTableEntry])
  ) {
    let localization =
      preferredLanguages.lazy.compactMap { Self.match($0, in: localizations) }.first ?? "en"
    self.localization = localization
    locale = Locale(identifier: localization)
    (rule, entries) = table(localization)
  }

  /// The localization for one BCP-47 tag, as the Mac app matches it
  /// (`desktop/crates/app/src/l10n/locale.rs`): Chinese is Traditional for
  /// `Hant` or a Taiwan, Hong Kong or Macau region without `Hans`, otherwise
  /// Simplified; any other language matches on its language alone.
  public static func match(_ tag: String, in localizations: [String]) -> String? {
    let parts = tag.replacingOccurrences(of: "_", with: "-").lowercased()
      .split(separator: "-").map(String.init)
    guard let language = parts.first else { return nil }
    let rest = parts.dropFirst()
    if language == "zh" {
      let traditional =
        rest.contains("hant")
        || (!rest.contains("hans") && rest.contains { ["tw", "hk", "mo"].contains($0) })
      let match = traditional ? "zh-Hant" : "zh-Hans"
      return localizations.contains(match) ? match : nil
    }
    return localizations.first { $0.lowercased() == language }
  }

  /// A string without placeholders, as the ARB file has it; the key itself
  /// for one the table lacks, as a bundle's lookup gives.
  public func text(_ key: String) -> String {
    switch entries[key] {
    case .text(let text)?, .format(let text)?, .plural(let text, _)?: return text
    case nil: return key
    }
  }

  /// A string with its placeholders filled, in the generated positional
  /// order; plurals follow this localization's rule.
  public func format(_ key: String, _ arguments: [CVarArg]) -> String {
    switch entries[key] {
    case .text(let text)?:
      return text
    case .format(let format)?:
      return String(format: format, locale: locale, arguments: arguments)
    case .plural(var format, let variables)?:
      for variable in variables {
        let index = variable.argument - 1
        let count = arguments.indices.contains(index) ? arguments[index] as? Int ?? 0 : 0
        format = format.replacingOccurrences(
          of: "%\(variable.argument)$#@\(variable.name)@",
          with: rule.pick(count, from: variable.cases)
        )
      }
      return String(format: format, locale: locale, arguments: arguments)
    case nil:
      return key
    }
  }
}

/// The app's strings for native screens: `ConduitStrings(languageTag:)`, then
/// one generated accessor per key in `keys.txt`.
public struct ConduitStrings: Sendable {
  public let table: StringTable

  /// The strings in the app's language: `languageTag` is the one chosen in
  /// the app's settings, or nil to follow the system's preferred languages.
  public init(languageTag: String?, preferredLanguages: [String] = Locale.preferredLanguages) {
    table = StringTable(
      localizations: Self.localizations,
      preferredLanguages: languageTag.map { [$0] + preferredLanguages } ?? preferredLanguages,
      table: Self.table
    )
  }

  /// The localization in use, such as `pl` or `zh-Hant`.
  public var localization: String { table.localization }
}
