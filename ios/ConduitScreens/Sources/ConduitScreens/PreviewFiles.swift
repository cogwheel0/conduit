import Foundation

/// The files the chat page's previews show: each written, protected, in a
/// folder of its own under `root`, and deleted when its preview ends,
/// whichever way it ends (Quick Look's callback, its view going, a
/// dismissal the page asked for). An ending is for its own file: a late one
/// never deletes a newer preview's. A file still held when another is
/// written, or when the page lets go of these, is deleted then. One the app
/// ended over goes before the next run writes its first.
@MainActor
final class PreviewFiles {
  struct File: Hashable {
    let folder: URL
    let url: URL
  }

  /// The start of every folder's name here, and after it which run of the
  /// app made it: the pages of one run leave each other's alone.
  private static let prefix = "conduit-preview-"
  private static let run = prefix + UUID().uuidString + "-"

  private let root: URL
  /// The file of the one preview, on screen or on its way there: Quick Look
  /// takes a second to come up.
  private(set) var current: File?
  /// `current`'s preview is on screen.
  private var isShown = false
  /// The page's turn: another file opened, another chat showing, or the page
  /// stopping, ends it. A file asked for in an earlier turn is not
  /// shown any more.
  private(set) var turn = 0

  init(root: URL = FileManager.default.temporaryDirectory) {
    self.root = root
  }

  deinit {
    if let current { try? FileManager.default.removeItem(at: current.folder) }
  }

  /// Another file is opened, another chat shows, or the page stops: what
  /// was asked for until now is not written. A file whose preview is still on
  /// its way goes at once; one on screen when that ends.
  func leave() {
    turn += 1
    if let current, !isShown { ended(current) }
  }

  /// `data` as `name`, for a show asked for in `turn` (now when nil). Nil,
  /// with nothing written, when that turn has ended.
  func write(_ data: Data, name: String, turn asked: Int?) throws -> File? {
    guard asked ?? turn == turn else { return nil }
    return try write(data, name: name)
  }

  /// `data` as `name` in a new folder. Throws when it cannot be written;
  /// nothing is left behind then.
  func write(_ data: Data, name: String) throws -> File {
    if let current { ended(current) }
    removeEarlierRuns()
    let folder = root.appendingPathComponent(Self.run + UUID().uuidString, isDirectory: true)
    let file = File(folder: folder, url: folder.appendingPathComponent(name))
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try data.write(to: file.url, options: .completeFileProtection)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    current = file
    isShown = false
    return file
  }

  /// Folders alone: a link by such a name is not ours, nor what it leads to.
  private func removeEarlierRuns() {
    let entries = try? FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isDirectoryKey])
    for entry in entries ?? [] {
      let name = entry.lastPathComponent
      guard name.hasPrefix(Self.prefix), !name.hasPrefix(Self.run),
        (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
      else { continue }
      try? FileManager.default.removeItem(at: entry)
    }
  }

  /// `file`'s preview has come up. False when it is not the one asked for any
  /// more: it has to go again.
  func shown(_ file: File) -> Bool {
    guard current == file else { return false }
    isShown = true
    return true
  }

  /// `file`'s preview ended: its folder goes. Said more than once, or late,
  /// it changes nothing else.
  func ended(_ file: File) {
    try? FileManager.default.removeItem(at: file.folder)
    if current == file { current = nil }
  }
}
