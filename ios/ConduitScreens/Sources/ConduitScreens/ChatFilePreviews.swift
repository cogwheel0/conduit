#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import QuickLook
  import UIKit
  import UniformTypeIdentifiers

  /// A message's files opened over the transcript in Quick Look: an image
  /// the chat holds inline, or a file a server holds, fetched through the
  /// host (`ChatFiles`). The bytes are held in memory only until they are
  /// written, protected, as one file in a folder of its own under the
  /// temporary directory, which goes when the preview goes (or at once, if
  /// it never shows). Quick Look offers Share itself.
  @MainActor
  final class ChatFilePreviews {
    weak var host: UIViewController?
    var stepAside: () -> Void = {}
    var say: (String) -> Void = { _ in }
    var strings: ConduitStrings
    /// Nil without a host: a server's file then steps aside.
    let files: ChatFiles?
    /// The one preview up, which owns its file until it goes.
    private var source: PreviewSource?
    private weak var preview: QLPreviewController?
    /// The fetch out, and which one it is: a cancelled fetch that ends
    /// later does not clear a newer one.
    private var task: (ticket: Int, task: Task<Void, Never>)?
    private var tickets = 0

    init(files: ChatFiles?, strings: ConduitStrings) {
      self.files = files
      self.strings = strings
    }

    /// Whether `file` is being fetched: its chip shows it.
    func isOpening(_ file: ChatFileDto) -> Bool {
      guard let id = file.id, let files else { return false }
      return files.opening == id
    }

    func open(_ file: ChatFileDto) {
      switch ChatFileWay(file) {
      case .inline:
        guard let data = InlineImage.data(file.dataUrl) else { return stepAside() }
        show(data, name: file.name, contentType: file.contentType)
      case .server:
        guard let files else { return stepAside() }
        // One at a time: the chip of the file arriving shows it.
        guard task == nil else { return }
        tickets += 1
        let ticket = tickets
        task = (
          ticket,
          Task { [weak self] in
            let opened = await files.open(file)
            guard let self else { return }
            if self.task?.ticket == ticket { self.task = nil }
            switch opened {
            case .file(let data, let contentType)?: self.show(data, name: file.name, contentType: contentType)
            case .failed?: self.say(self.strings.nativeChatPageFileNotOpened)
            case .ignored?, nil: break
            }
          }
        )
      case .standardPage: stepAside()
      case .nameOnly: break
      }
    }

    /// The page left, or shows another chat: a file still arriving is let
    /// go (the host is told at once), and a preview of the last chat's goes.
    func leave(closingPreview: Bool) {
      task?.task.cancel()
      task = nil
      guard closingPreview, let preview, !preview.isBeingDismissed else { return }
      preview.presentingViewController?.dismiss(animated: false)
    }

    private func show(_ data: Data, name: String, contentType: String?) {
      // Something is up already, or the page is not on screen: nothing is
      // written that could not show.
      guard let host, host.presentedViewController == nil, host.viewIfLoaded?.window != nil else { return }
      let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("conduit-preview-\(UUID().uuidString)", isDirectory: true)
      let url = folder.appendingPathComponent(Self.fileName(name, contentType: contentType, fallback: strings.file))
      let source = PreviewSource(folder: folder, url: url)
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try data.write(to: url, options: .completeFileProtection)
      } catch {
        say(strings.nativeChatPageFileNotOpened)
        return
      }
      self.source = source
      let preview = QLPreviewController()
      preview.dataSource = source
      preview.delegate = source
      preview.overrideUserInterfaceStyle = host.traitCollection.userInterfaceStyle
      source.onDismiss = { [weak self, weak source] in
        if self?.source === source { self?.source = nil }
      }
      self.preview = preview
      host.present(preview, animated: true)
    }

    /// The name Quick Look shows, one path segment, with an extension that
    /// says its type when the name has none.
    static func fileName(_ name: String, contentType: String?, fallback: String) -> String {
      var base = (name as NSString).lastPathComponent
        .replacingOccurrences(of: ":", with: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if base.isEmpty || base == "." || base == ".." { base = fallback }
      var ext = (base as NSString).pathExtension
      var stem = (base as NSString).deletingPathExtension
      if ext.isEmpty, let type = contentType.flatMap({ UTType(mimeType: $0) }), let preferred = type.preferredFilenameExtension {
        ext = preferred
        stem = base
      }
      stem = String(stem.prefix(120))
      return ext.isEmpty ? stem : "\(stem).\(ext.prefix(16))"
    }
  }

  /// A Quick Look preview's one item, a file it owns in a folder of its
  /// own: removed when the preview goes, or with the source if it never
  /// showed.
  private final class PreviewSource: NSObject, QLPreviewControllerDataSource,
    QLPreviewControllerDelegate
  {
    let folder: URL
    let url: URL
    var onDismiss: (() -> Void)?
    init(folder: URL, url: URL) {
      self.folder = folder
      self.url = url
    }
    deinit { try? FileManager.default.removeItem(at: folder) }
    func previewControllerDidDismiss(_ controller: QLPreviewController) { onDismiss?() }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
      url as NSURL
    }
  }

  /// An image stored in the chat itself, as a `data:` address.
  enum InlineImage {
    static func data(_ dataUrl: String?) -> Data? {
      guard let dataUrl, dataUrl.hasPrefix("data:"), let comma = dataUrl.firstIndex(of: ",") else {
        return nil
      }
      let header = dataUrl[..<comma]
      guard header.hasSuffix(";base64") else { return nil }
      return Data(base64Encoded: String(dataUrl[dataUrl.index(after: comma)...]), options: .ignoreUnknownCharacters)
    }

    /// A small picture of it, decoded at the size it is drawn.
    static func thumbnail(_ data: Data, side: CGFloat) -> UIImage? {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: side * UIScreen.main.scale,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ]
      guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return nil
      }
      return UIImage(cgImage: image)
    }
  }
#endif
