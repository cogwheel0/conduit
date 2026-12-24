#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import QuickLook
  import UIKit

  /// A message's files opened over the transcript in Quick Look: an image
  /// the chat holds inline, or a file a server holds, fetched through the
  /// host (`ChatFiles`). The bytes are held in memory only until they are
  /// written, protected, as one file in a folder of its own
  /// (`PreviewFiles`), which goes when its preview ends: by Quick Look's
  /// callback, by its view going (Quick Look may skip the callback), or by
  /// the dismissal the page asks for when another chat shows or the page
  /// stops, whichever comes first. Quick Look offers Share itself.
  @MainActor
  final class ChatFilePreviews {
    weak var host: UIViewController?
    var stepAside: () -> Void = {}
    var say: (String) -> Void = { _ in }
    var strings: ConduitStrings
    /// Nil without a host: a server's file then steps aside.
    let files: ChatFiles?
    /// The one preview up, its source and the file it shows.
    private var source: PreviewSource?
    private weak var preview: QLPreviewController?
    private let previewFiles = PreviewFiles()
    /// The fetch out. `previewFiles.turn` says which opening it is for.
    private var task: Task<Void, Never>?

    init(files: ChatFiles?, strings: ConduitStrings) {
      self.files = files
      self.strings = strings
    }

    /// Whether `file` is being fetched: its chip shows it.
    func isOpening(_ file: ChatFileDto) -> Bool {
      guard let opening = files?.opening else { return false }
      return opening == ChatFileWay(file)
    }

    /// One at a time, the last one tapped. Once it has come it shows if
    /// `drawn`: an answer on screen draws this very file.
    func open(_ file: ChatFileDto, drawn: @escaping () -> Bool) {
      switch ChatFileWay(file) {
      case .inline:
        guard let data = InlineImage.data(file.dataUrl) else { return stepAside() }
        let turn = begin()
        show(data, name: file.name, contentType: file.contentType, turn: turn, drawn: drawn)
      case .server, .terminal:
        guard let files else { return stepAside() }
        guard !isOpening(file) else { return }
        let turn = begin()
        task = Task { [weak self] in
          let opened = await files.open(file, drawn: drawn)
          guard let self, self.previewFiles.turn == turn else { return }
          self.task = nil
          switch opened {
          case .file(let data, let contentType, let name)?:
            self.show(data, name: name ?? file.name, contentType: contentType, only: name != nil, turn: turn, drawn: drawn)
          case .words(let data)?:
            self.show(data, name: PreviewName.text(file.name), contentType: "text/plain", turn: turn, drawn: drawn)
          case .failed?: self.say(self.strings.nativeChatPageFileNotOpened)
          case .ignored?, nil: break
          }
        }
      case .standardPage: stepAside()
      case .nameOnly: break
      }
    }

    /// Ends the opening before and gives the new one's turn.
    private func begin() -> Int {
      endTap()
      return previewFiles.turn
    }

    private func endTap() {
      // One read already, waiting on a closing sheet, is not written then.
      previewFiles.leave()
      task?.cancel()
      task = nil
      files?.forget()
    }

    /// The page stopped, or shows another chat: a file still arriving is
    /// let go (the host is told at once), and a preview of the last chat's
    /// goes with its file once its dismissal completes.
    func leave() {
      endTap()
      guard let source else { return }
      guard let preview, let presenter = preview.presentingViewController, !preview.isBeingDismissed else {
        end(source)
        return
      }
      presenter.dismiss(animated: false) { [weak self] in self?.end(source) }
    }

    /// `source`'s preview ended, by whichever way came first: its file goes.
    /// A later report of the same ending, or of an older preview's, leaves
    /// a newer preview and its file alone.
    private func end(_ source: PreviewSource) {
      previewFiles.ended(source.file)
      if self.source === source { self.source = nil }
    }

    /// Shows `data` for the opening of `turn`, if `drawn`. With `only`,
    /// one Quick Look has no view for says so instead of showing its icon.
    private func show(
      _ data: Data, name: String, contentType: String?, only: Bool = false, turn: Int, drawn: @escaping () -> Bool
    ) {
      guard drawn() else { return }
      // The page is not on screen: nothing is written that could not show.
      guard let host, host.viewIfLoaded?.window != nil else { return }
      // A sheet opened while the file arrived (an embed, a diff): the file
      // shows over it, as asked, rather than being dropped unsaid. Over a
      // preview already up it is not shown: one at a time.
      var presenter: UIViewController = host
      while let presented = presenter.presentedViewController, !presented.isBeingDismissed { presenter = presented }
      guard !(presenter is QLPreviewController) else { return }
      // A sheet still closing over it: UIKit would refuse the preview, so it
      // waits for that dismissal to end, then tries again.
      if let closing = presenter.presentedViewController, let coordinator = closing.transitionCoordinator {
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
          self?.show(data, name: name, contentType: contentType, only: only, turn: turn, drawn: drawn)
        }
        return
      }
      let file: PreviewFiles.File
      do {
        guard
          let written = try previewFiles.write(
            data, name: PreviewName.file(name, contentType: contentType, fallback: strings.file), turn: turn)
        else { return }
        file = written
      } catch {
        say(strings.nativeChatPageFileNotOpened)
        return
      }
      if only, !QLPreviewController.canPreview(file.url as NSURL) {
        previewFiles.ended(file)
        say(strings.nativeChatPageFileNotOpened)
        return
      }
      let source = PreviewSource(file: file)
      self.source = source
      let preview = FilePreviewController()
      preview.dataSource = source
      preview.delegate = source
      preview.overrideUserInterfaceStyle = presenter.traitCollection.userInterfaceStyle
      let ended = { [weak self, weak source] in
        guard let self, let source else { return }
        self.end(source)
      }
      source.onDismiss = ended
      preview.onGone = ended
      self.preview = preview
      presenter.present(preview, animated: true)
      // UIKit sets the presenter at once when it takes a preview. One it did
      // not take never ends, so its file goes now.
      let accepted = preview.presentingViewController != nil
      previewFiles.presented(file, accepted: accepted)
      if !accepted {
        end(source)
        say(strings.nativeChatPageFileNotOpened)
      }
    }
  }

  /// Reports its view going for good, as Quick Look may skip
  /// `previewControllerDidDismiss` (as `NativeImageViewerController` in
  /// `ios/Runner` found). A screen over it (the share sheet) is not going.
  private final class FilePreviewController: QLPreviewController {
    var onGone: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard isBeingDismissed || presentingViewController == nil else { return }
      let onGone = self.onGone
      self.onGone = nil
      onGone?()
    }
  }

  /// A Quick Look preview's one item, a file `PreviewFiles` holds.
  private final class PreviewSource: NSObject, QLPreviewControllerDataSource,
    QLPreviewControllerDelegate
  {
    let file: PreviewFiles.File
    var url: URL { file.url }
    var onDismiss: (() -> Void)?
    init(file: PreviewFiles.File) { self.file = file }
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
