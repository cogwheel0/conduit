import Foundation
import UniformTypeIdentifiers
import os

/// Images pasted into the native chat page's field. They are copied into
/// the app's staging folder for picks, as the page's pickers copy theirs,
/// and handed to the app, which takes them as photos picked for the chat
/// that shows. Flutter's own field takes the same pastes
/// (`NativePasteBridge`): these types, in this order, at most four images,
/// each up to 20 MB.
enum PastedImages {
  static let types: [UTType] = [.gif, .png, .jpeg, .webP, .tiff, .heic, .heif, .bmp]
  static let limit = 4
  static let maxBytes = 20 * 1024 * 1024

  private static let log = Logger(subsystem: "app.cogwheel.conduit", category: "native-chat-page")

  /// What a paste is for: the chat shown, which showing of it, the app's
  /// attach generation (which also moves on with New Chat from one new chat
  /// to the next, and with another account or session), and how many
  /// question edits had begun: an edit takes no paste, even one begun and
  /// cancelled while the images were copied.
  struct Owner: Equatable {
    var chatId: String?
    var conversation: Int
    var generation: Int
    var edits = 0
  }

  /// The images among `providers` the app takes, each with the type it is
  /// read as.
  static func taken(_ providers: [NSItemProvider]) -> [(NSItemProvider, UTType)] {
    let images = providers.compactMap { provider in
      types.first { provider.hasItemConformingToTypeIdentifier($0.identifier) }.map { (provider, $0) }
    }
    return Array(images.prefix(limit))
  }

  /// Copies each of `images` into `folder` and calls `done`, on a queue of
  /// its own, with the copies in order and the names they are shown by.
  /// What cannot be read or copied, or is over `maxBytes`, is left out, and
  /// nothing is said of it, as Flutter's paste says nothing.
  static func stage(
    _ images: [(NSItemProvider, UTType)], into folder: URL = StagedPicks.directory, at date: Date = Date(),
    done: @escaping ([(URL, String)]) -> Void
  ) {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd_HHmmss"
    let stamp = formatter.string(from: date)
    let group = DispatchGroup()
    let lock = NSLock()
    var staged: [(Int, URL, String)] = []
    for (index, (provider, type)) in images.enumerated() {
      let base =
        provider.suggestedName.map { ($0 as NSString).deletingPathExtension }
        ?? (images.count > 1 ? "pasted_\(stamp)_\(index + 1)" : "pasted_\(stamp)")
      let name = "\(base).\(type.preferredFilenameExtension ?? "img")"
      group.enter()
      // The file is valid only inside the callback: copied there.
      provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        defer { group.leave() }
        let size = url.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        guard let url, size > 0, size <= maxBytes, let copy = StagedPicks.copy(url, name: name, in: folder)
        else {
          log.notice("paste-not-copied")
          return
        }
        lock.lock()
        staged.append((index, copy, name))
        lock.unlock()
      }
    }
    group.notify(queue: .global(qos: .userInitiated)) {
      done(staged.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) })
    }
  }

  /// Whether `staged`, pasted for `owner`, still goes to the app: only
  /// while the same chat shows (`shown`; nil once the page has gone).
  /// Otherwise its copies are removed here, as nothing else will.
  static func keeps(
    _ staged: [(URL, String)], pastedFor owner: Owner, shown: Owner?, folder: URL = StagedPicks.directory
  ) -> Bool {
    guard !staged.isEmpty else { return false }
    if shown == owner { return true }
    StagedPicks.discard(staged.map(\.0.path), in: folder)
    return false
  }
}

#if os(iOS)
  import UIKit

  extension ChatPageContentController {
    /// A paste in the field holding images the app takes: they are copied
    /// and handed to the app for the chat that shows now. True when the
    /// paste is the page's; false leaves it to the field (its text).
    func pasteImages(_ providers: [NSItemProvider]) -> Bool {
      let images = PastedImages.taken(providers)
      guard !images.isEmpty, let owner = pasteOwner else { return false }
      PastedImages.stage(images) { [weak self] staged in
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            guard PastedImages.keeps(staged, pastedFor: owner, shown: self?.pasteOwner), let self else { return }
            self.handOff?(
              .pasteImages(paths: staged.map(\.0.path), names: staged.map(\.1), owner: owner.generation))
          }
        }
      }
      return true
    }

    /// What a paste now is for; nil where the app takes none, or while a
    /// question is edited.
    private var pasteOwner: PastedImages.Owner? {
      guard editingQuestion == nil else { return nil }
      return facts.pasteOwner.map {
        PastedImages.Owner(
          chatId: facts.chatId, conversation: model?.conversation ?? -1, generation: $0, edits: edits.begun)
      }
    }
  }
#endif
