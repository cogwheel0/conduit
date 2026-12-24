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
  /// callback, by its view going (Quick Look may skip the callback), by its
  /// controller going without ever having come up, or by the dismissal the
  /// page asks for when another chat shows or the page stops, whichever comes
  /// first. Quick Look offers Share itself.
  @MainActor
  final class ChatFilePreviews {
    weak var host: UIViewController?
    var stepAside: () -> Void = {}
    var say: (String) -> Void = { _ in }
    var strings: ConduitStrings
    /// Nil without a host: a server's file then steps aside.
    let files: ChatFiles?
    /// The one preview, up or on its way: UIKit holds it.
    private weak var preview: FilePreviewController?
    private let previewFiles = PreviewFiles()
    /// The fetch out. `previewFiles.turn` says which opening it is for.
    private var task: Task<Void, Never>?

    init(files: ChatFiles?, strings: ConduitStrings) {
      self.files = files
      self.strings = strings
    }

    /// Whether `file` is being fetched, or its preview is on its way: its chip
    /// shows it.
    func isOpening(_ file: ChatFileDto) -> Bool {
      if let preview, preview.isStarting, ChatFileWay(preview.shows) == ChatFileWay(file) { return true }
      guard let opening = files?.opening else { return false }
      return opening == ChatFileWay(file)
    }

    /// One at a time, the last one tapped. Once one has been read, its
    /// preview is on its way, and a tap does nothing until it is up. Behind
    /// one that is to go (the last chat's), or that takes too long, the file
    /// opens once that one has gone: UIKit shows none before.
    func open(_ file: ChatFileDto) {
      if let preview, preview.isInTheWay {
        if preview.isStarting, preview.isWanted() { return }
        let turn = begin()
        preview.whenGone { [weak self] in
          guard let self, self.previewFiles.turn == turn else { return }
          self.open(file)
        }
        return
      }
      switch ChatFileWay(file) {
      case .inline(let dataUrl):
        guard let data = InlineImage.data(dataUrl) else { return stepAside() }
        let turn = begin()
        // A drawing the chat holds (SVG) is shown as its source.
        let words = PreviewName.held(file.name, contentType: file.contentType) == .words
        show(
          file, data, name: words ? PreviewName.text(file.name) : file.name,
          contentType: words ? "text/plain" : file.contentType, turn: turn)
      case .server, .terminal:
        guard let files else { return stepAside() }
        guard !isOpening(file) else { return }
        let turn = begin()
        task = Task { [weak self] in
          let opened = await files.open(file)
          guard let self, self.previewFiles.turn == turn else { return }
          self.task = nil
          switch opened {
          case .file(let data, let contentType, let name)?:
            self.show(file, data, name: name ?? file.name, contentType: contentType, only: name != nil, turn: turn)
          case .words(let data)?:
            self.show(file, data, name: PreviewName.text(file.name), contentType: "text/plain", turn: turn)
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
      // One read already, waiting on a closing sheet, is not written then,
      // and one whose preview is on its way goes.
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
      preview?.goAway()
    }

    /// `preview` ended, by whichever way came first: its file goes. A later
    /// report of the same ending, or of an older preview's, leaves a newer
    /// preview and its file alone.
    private func end(_ file: PreviewFiles.File, cameUp: Bool) {
      // UIKit let it go though it was still asked for: something else is up.
      let refused = !cameUp && previewFiles.current == file
      previewFiles.ended(file)
      files?.onChange?()
      guard refused else { return }
      let turn = previewFiles.turn
      // Not in the middle of a controller's end, nor in the next chat.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.previewFiles.turn == turn else { return }
        self.say(self.strings.nativeChatPageFileNotOpened)
      }
    }

    /// Shows `data` for the opening of `turn`. With `only`, one Quick Look has
    /// no view for says so instead of showing its icon.
    private func show(
      _ shows: ChatFileDto, _ data: Data, name: String, contentType: String?, only: Bool = false, turn: Int
    ) {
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
          self?.show(shows, data, name: name, contentType: contentType, only: only, turn: turn)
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
      let preview = FilePreviewController(shows: shows, source: PreviewSource(file: file))
      preview.overrideUserInterfaceStyle = presenter.traitCollection.userInterfaceStyle
      preview.isWanted = { [weak self] in self?.previewFiles.current == file }
      preview.onGone = { [weak self] cameUp in self?.end(file, cameUp: cameUp) }
      self.preview = preview
      // Quick Look comes up when its extension has started, a second later on
      // iOS 27: until then it has no presenter, which is no refusal.
      presenter.present(preview, animated: true) { [weak self, weak preview] in
        guard let preview else { return }
        guard let self, self.previewFiles.shown(file) else { return preview.goAway() }
        preview.cameUp()
        self.files?.onChange?()
      }
      files?.onChange?()
    }
  }

  /// One file's preview, which holds what it shows. It reports its end once:
  /// its view going for good, as Quick Look may skip
  /// `previewControllerDidDismiss` (as `NativeImageViewerController` in
  /// `ios/Runner` found; a screen over it, the share sheet, is not that), or
  /// itself going without having come up, when UIKit would not take it.
  private final class FilePreviewController: QLPreviewController {
    let shows: ChatFileDto
    private(set) var source: PreviewSource?
    /// Whether it is still asked for as it comes up.
    var isWanted: () -> Bool = { false }
    var onGone: ((_ cameUp: Bool) -> Void)?
    /// Asked for, and not up yet. One that takes longer than Quick Look ever
    /// does keeps no other from being shown.
    var isStarting: Bool { !isUp && onGone != nil && asked.timeIntervalSinceNow > -10 }
    /// On its way, however long that takes, or told to go and not gone yet.
    var isInTheWay: Bool { onGone != nil && (!isUp || toldToGo) }
    private let asked = Date()
    private var toldToGo = false
    private var isUp = false

    init(shows: ChatFileDto, source: PreviewSource) {
      self.shows = shows
      self.source = source
      super.init(nibName: nil, bundle: nil)
      dataSource = source
      delegate = source
      source.onDismiss = { [weak self] in self?.gone() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("made in code") }

    func cameUp() { isUp = true }

    /// `then` runs after it has gone, and not in the middle of its end.
    func whenGone(_ then: @escaping @MainActor () -> Void) {
      let before = onGone
      onGone = { cameUp in
        before?(cameUp)
        DispatchQueue.main.async(execute: then)
      }
    }

    /// Takes it off the screen. One on its way is left to come up, and is told
    /// to go then: nothing calls it off before.
    func goAway() {
      if presentingViewController == nil, !isUp { return }
      toldToGo = true
      guard let presenter = presentingViewController, !isBeingDismissed else { return gone() }
      presenter.dismiss(animated: false) { [weak self] in self?.gone() }
    }

    private func gone() {
      let onGone = self.onGone
      self.onGone = nil
      onGone?(isUp)
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      // Another chat shows since, or the page has stopped.
      if !isUp, !isWanted() { view.isHidden = true }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard isBeingDismissed || presentingViewController == nil else { return }
      gone()
    }

    deinit { onGone?(isUp) }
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
