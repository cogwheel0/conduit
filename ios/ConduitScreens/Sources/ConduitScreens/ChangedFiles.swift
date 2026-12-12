import ConduitProtocol
import Foundation

/// A Hermes reply's changed files as the chat page lists them, and one
/// file's lines as its diff sheet shows them. Paths and lines are a model's
/// or a server's text: shown, never opened, read or made into links.
enum ChangedFiles {
  /// The most files the block lists before it sums up the rest, as
  /// Flutter's card does.
  static let listed = 6

  /// The core's `hermesDiffDisplayPath`, copied because the working
  /// directory reaches the page only live (`HermesWork.workingDirectory`),
  /// never with the block. Both run the cases in
  /// `packages/conduit_core/test/fixtures/transcript/changed_file_path.json`.
  /// Lengths and prefixes are compared in UTF-16 units, as Dart's are.
  static func shownPath(_ path: String, workingDirectory: String?) -> String {
    guard
      let directory = resolved(workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
      let file = resolved(path), !directory.hasSuffix("/")
    else { return path }
    let root = directory + "/"
    let inside =
      startsWithDrive(directory)
      ? lowered(file).utf16.starts(with: lowered(root).utf16)
      : file.utf16.starts(with: root.utf16)
    guard inside, let shown = String(file.utf16.dropFirst(root.utf16.count)) else { return path }
    return shown
  }

  /// `value` lowercased as Dart's `toLowerCase` does it: one scalar for one
  /// (the simple mapping), so its length stays and the prefix cut stays in
  /// place. Swift's `lowercased()` makes U+0130 two (`i` and U+0307).
  private static func lowered(_ value: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in value.unicodeScalars {
      scalars.append(scalar.properties.lowercaseMapping.unicodeScalars.first ?? scalar)
    }
    return String(scalars)
  }

  /// `value` with `\` as `/` and its empty, `.` and `..` segments resolved;
  /// nil unless it is absolute (`/…` or `C:/…`) and stays under its root.
  private static func resolved(_ value: String) -> String? {
    let slashed = value.replacingOccurrences(of: "\\", with: "/")
    let prefix: String
    if slashed.hasPrefix("/") {
      prefix = "/"
    } else if startsWithDrive(slashed) {
      prefix = String(slashed.prefix(3))
    } else {
      return nil
    }
    var segments: [Substring] = []
    for segment in slashed.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false) {
      if segment.isEmpty || segment == "." { continue }
      if segment != ".." {
        segments.append(segment)
      } else if segments.isEmpty {
        return nil
      } else {
        segments.removeLast()
      }
    }
    return prefix + segments.joined(separator: "/")
  }

  /// `C:/…`: an ASCII letter, a colon and a slash.
  private static func startsWithDrive(_ value: String) -> Bool {
    let scalars = Array(value.unicodeScalars.prefix(3))
    guard scalars.count == 3, scalars[0].isASCII, CharacterSet.letters.contains(scalars[0]) else { return false }
    return scalars[1] == ":" && scalars[2] == "/"
  }

  /// The file's own name: the last part of its path (the core's
  /// `HermesDiffFile.name`).
  static func name(_ path: String) -> String {
    let slashed = path.replacingOccurrences(of: "\\", with: "/")
    return slashed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? slashed
  }

  /// The folders before the name in a shown path, its last separator kept;
  /// empty for a bare name.
  static func folder(_ shown: String) -> String {
    guard let slash = shown.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return "" }
    return String(shown[...slash])
  }

  /// What VoiceOver says for a listed file: its name, the folders shown
  /// beside it (two files of one name differ there), and its counts.
  static func spoken(_ path: String, workingDirectory: String?, unnamed: String, counts: String) -> String {
    let named = path.isEmpty ? unnamed : name(path)
    let shown = folder(shownPath(path, workingDirectory: workingDirectory))
    return shown.isEmpty ? "\(named), \(counts)" : "\(named), \(shown), \(counts)"
  }

  /// The lines every file added and removed.
  static func totals(_ files: [ChangedFileDto]) -> (added: Int, removed: Int) {
    files.reduce((0, 0)) { ($0.0 + $1.added, $0.1 + $1.removed) }
  }

  /// One line of a file's diff as the sheet draws it.
  struct Line: Equatable {
    var kind: DiffLineKind
    /// What tells the line's kind apart without its colour: `+`, `−`, or a
    /// space for an unchanged line; none for a hunk header or a note.
    var sign: String
    /// The line's number in the file it is from: the old one for a removed
    /// line, else the new one.
    var number: Int?
    var text: String
    /// Where one edit of the file ends and the next begins (an empty note).
    var separator: Bool
  }

  /// `file`'s lines, and whether any of them is numbered (the sheet then
  /// keeps a column for numbers).
  static func lines(_ file: ChangedFileDto) -> (lines: [Line], numbered: Bool) {
    var numbered = false
    let lines = file.lines.map { line -> Line in
      if line.oldNumber != nil || line.newNumber != nil { numbered = true }
      let sign =
        switch line.kind {
        case .added: "+"
        case .removed: "\u{2212}"
        case .context: " "
        case .hunk, .note, .unknown: ""
        }
      return Line(
        kind: line.kind, sign: sign, number: line.kind == .removed ? line.oldNumber : line.newNumber ?? line.oldNumber,
        text: line.text, separator: line.kind == .note && line.text.isEmpty)
    }
    return (lines, numbered)
  }

  /// `file`'s diff as text a patch would hold, for Copy and Select Text:
  /// each line after its `+`, `-` or space; hunk headers and notes as they
  /// are.
  static func text(_ file: ChangedFileDto) -> String {
    file.lines.map { line in
      switch line.kind {
      case .added: "+" + line.text
      case .removed: "-" + line.text
      case .context: " " + line.text
      case .hunk, .note, .unknown: line.text
      }
    }.joined(separator: "\n")
  }
}
