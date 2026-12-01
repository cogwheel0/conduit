import Foundation

/// The strings of one localization in a bundle of generated `.lproj`
/// folders.
///
/// The localization is chosen here, not by the bundle: the app's language
/// can be set apart from the system's, and `Bundle`'s own lookup only
/// follows the system's.
public struct StringTable {
  /// The localization chosen, such as `pl` or `zh-Hant`.
  public let localization: String
  /// The `.lproj` folder the strings come from, as the bundle names it, or
  /// nil when the bundle has no folder for `localization` (a packaging
  /// fault: the strings are then English).
  public let folder: String?
  private let bundle: Bundle
  private let locale: Locale

  /// The table for the first of `preferredLanguages` (BCP-47 tags) the
  /// bundle has, else English.
  public init(bundle: Bundle, localizations: [String], preferredLanguages: [String]) {
    let localization =
      preferredLanguages.lazy.compactMap { Self.match($0, in: localizations) }.first ?? "en"
    self.localization = localization
    locale = Locale(identifier: localization)
    // SwiftPM's native build system lower-cases localization folders
    // (`zh-hant.lproj`), and Bundle's lookup by name is case-sensitive even
    // on a case-insensitive disk, so the folder is found by listing them.
    let folders = bundle.paths(forResourcesOfType: "lproj", inDirectory: nil)
    func lproj(_ name: String) -> String? {
      folders.first {
        URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
          .caseInsensitiveCompare(name) == .orderedSame
      }
    }
    let path = lproj(localization)
    self.folder = path.map { URL(fileURLWithPath: $0).lastPathComponent }
    self.bundle = (path ?? lproj("en")).flatMap(Bundle.init(path:)) ?? bundle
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

  /// A string without placeholders, as the ARB file has it.
  public func text(_ key: String) -> String {
    bundle.localizedString(forKey: key, value: nil, table: nil)
  }

  /// A string with its placeholders filled, in the generated positional
  /// order; plurals follow this localization's rules.
  public func format(_ key: String, _ arguments: [CVarArg]) -> String {
    let format = bundle.localizedString(forKey: key, value: nil, table: nil)
    return String(format: format, locale: locale, arguments: arguments)
  }
}

/// The app's strings for native screens: `ConduitStrings(languageTag:)`, then
/// one generated accessor per key in `keys.txt`.
public struct ConduitStrings {
  public let table: StringTable

  /// The strings in the app's language: `languageTag` is the one chosen in
  /// the app's settings, or nil to follow the system's preferred languages.
  public init(languageTag: String?, preferredLanguages: [String] = Locale.preferredLanguages) {
    table = StringTable(
      bundle: .module,
      localizations: Self.localizations,
      preferredLanguages: languageTag.map { [$0] + preferredLanguages } ?? preferredLanguages
    )
  }

  /// The `.lproj` name in use, such as `pl` or `zh-Hant`.
  public var localization: String { table.localization }
}
