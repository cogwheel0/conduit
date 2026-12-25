import Foundation
import UniformTypeIdentifiers

/// The name a file is written under for Quick Look, which goes by its ending
/// alone.
enum PreviewName {
  /// How a file is shown.
  enum Shown: Equatable {
    /// Its text, as written.
    case words
    /// Itself, under this name.
    case file(String)
    /// Not here: neither text nor a picture, a PDF, video or audio.
    case not
  }

  /// The model chose the name and the terminal says the type, and either may
  /// be wrong. A name or a type that says HTML, SVG or XML makes it text: a
  /// page a model wrote is never drawn. Else the type decides, and the name
  /// where the type says nothing; the ending is always the type's, or one of a
  /// kind shown here where the type isn't known.
  static func shown(_ name: String, contentType: String) -> Shown {
    let name = clean(name)
    let type = contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
    let says = UTType(mimeType: type)
    let ending = UTType(filenameExtension: (name as NSString).pathExtension)
    let unsaid = type.isEmpty || type == "application/octet-stream"
    if type.hasPrefix("text/") || isPage(name, contentType: type) { return .words }
    if (unsaid ? ending : says)?.conforms(to: .text) == true { return .words }
    let isMedia = ["image/", "audio/", "video/"].contains { type.hasPrefix($0) } || isMedia(says)
    guard unsaid || isMedia else { return .not }
    guard let says, Self.isMedia(says) else { return Self.isMedia(ending) ? .file(name) : .not }
    if let ending, ending.conforms(to: says) || says.conforms(to: ending) { return .file(name) }
    guard let ext = says.preferredFilenameExtension else { return .not }
    return .file("\(name).\(ext)")
  }

  /// A file an Open WebUI server or the chat itself holds: a person's, or one a
  /// model wrote. Quick Look draws what it can of it, as a document, but no
  /// page: that is shown as its source (`preview_source.json`), and a web
  /// archive, which has none to read, not at all.
  static func held(_ name: String, contentType: String?) -> Shown {
    let name = clean(name)
    let type = (contentType ?? "").prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
    let ending = UTType(filenameExtension: (name as NSString).pathExtension)
    if [ending, UTType(mimeType: type)].contains(where: { $0?.conforms(to: .webArchive) == true }) { return .not }
    return isPage(name, contentType: type) ? .words : .file(name)
  }

  /// Whether the name or the type says HTML, SVG or XML; either may be wrong.
  private static func isPage(_ name: String, contentType type: String) -> Bool {
    type.hasSuffix("+xml") || isMarkup(UTType(mimeType: type))
      || isMarkup(UTType(filenameExtension: (name as NSString).pathExtension))
  }

  private static func isMarkup(_ type: UTType?) -> Bool {
    guard let type else { return false }
    return [.html, .xml, .svg].contains { type.conforms(to: $0) }
  }

  private static func isMedia(_ type: UTType?) -> Bool {
    guard let type else { return false }
    return [.image, .pdf, .audiovisualContent].contains { type.conforms(to: $0) }
  }

  /// `name` as plain text: Quick Look would draw a page or a drawing instead
  /// of showing its source.
  static func text(_ name: String) -> String {
    ["txt", "csv", "log"].contains((name as NSString).pathExtension.lowercased()) ? name : "\(name).txt"
  }

  /// The name Quick Look shows, one path segment, with an extension that
  /// says its type when the name has none.
  static func file(_ name: String, contentType: String?, fallback: String) -> String {
    var base = clean(name)
    if base.isEmpty || base == "." || base == ".." { base = fallback }
    var ext = (base as NSString).pathExtension
    var stem = (base as NSString).deletingPathExtension
    if ext.isEmpty, let type = contentType.flatMap({ UTType(mimeType: $0) }), let preferred = type.preferredFilenameExtension {
      ext = preferred
      stem = base
    }
    ext = ext.isEmpty ? "" : ".\(ext.prefix(16))"
    // A name on disk has room for 255 bytes, not characters.
    while !stem.isEmpty, stem.utf8.count + ext.utf8.count > 255 { stem.removeLast() }
    return stem + ext
  }

  private static func clean(_ name: String) -> String {
    (name as NSString).lastPathComponent
      .replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
