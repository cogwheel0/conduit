import Foundation

/// The files the chat page's previews show: each written, protected, in a
/// folder of its own under `root`, and deleted when its preview ends,
/// whichever way it ends (Quick Look's callback, its view going, a
/// dismissal the page asked for). An ending is for its own file: a late one
/// never deletes a newer preview's. A file still held when another is
/// written, or when the page lets go of these, is deleted then.
@MainActor
final class PreviewFiles {
  struct File: Hashable {
    let folder: URL
    let url: URL
  }

  private let root: URL
  /// The file a preview shows now.
  private(set) var current: File?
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
  /// was asked for until now is not written.
  func leave() { turn += 1 }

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
    let folder = root.appendingPathComponent("conduit-preview-\(UUID().uuidString)", isDirectory: true)
    let file = File(folder: folder, url: folder.appendingPathComponent(name))
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try data.write(to: file.url, options: .completeFileProtection)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    current = file
    return file
  }

  /// UIKit showed `file`'s preview, or would not: a file whose preview
  /// never appeared goes at once, since no ending will ever come for it.
  func presented(_ file: File, accepted: Bool) {
    if !accepted { ended(file) }
  }

  /// `file`'s preview ended: its folder goes. Said more than once, or late,
  /// it changes nothing else.
  func ended(_ file: File) {
    try? FileManager.default.removeItem(at: file.folder)
    if current == file { current = nil }
  }
}
