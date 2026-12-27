import Foundation

/// The rule of the model picker's search, as the core has it
/// (`modelSelectorSearchLayout` and `modelSearchMatches`).
///
/// The app compiles this file too (`ios/Runner`): it does not link the
/// package in every build.
enum ModelSearch {
  /// What More Models lists: the models past the featured ones, and for a
  /// search every match among all of them. `texts` are what a model is found by.
  static func moreModels<Model>(
    _ more: [Model], all: [Model], query: String, texts: (Model) -> [String]
  ) -> [Model] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty ? more : all.filter { matches(query, texts($0)) }
  }

  /// Whether one of `texts` has `query` in it, whatever its case and accents.
  static func matches(_ query: String, _ texts: [String]) -> Bool {
    texts.contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
  }
}
