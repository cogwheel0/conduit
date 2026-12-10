#if os(iOS)
  import ConduitStrings
  import ImageIO
  import PhotosUI
  import UIKit
  import UniformTypeIdentifiers
  import os

  /// The app's attach panel, the one the standard chat page puts in place
  /// of the keyboard: the host builds it from the list the app's composer
  /// made, so the two pages show the same entries. The page puts it in its
  /// field's place of the keyboard.
  @MainActor
  public protocol ChatAttachmentPanelSource: AnyObject {
    /// The panel as the app last listed it, its taps going to `onSelect`
    /// (the action's id, and whether the tap puts the panel away); nil when
    /// it lists nothing.
    func panel(onSelect: @escaping (_ id: String, _ dismisses: Bool) -> Void) -> UIView?
  }

  /// A system picker the page presents for the app's composer.
  public enum ChatPicker: Equatable, Sendable {
    /// Files of the types named by extension; any with nil.
    case files(extensions: [String]?)
    case photos
    case camera
  }

  /// The system pickers, presented from the page. What they pick is copied
  /// into the app's staging folder for picks, as files and never decoded
  /// images, then handed to the app, which takes it as its own picks and
  /// removes the copies it does not keep.
  @MainActor
  final class NativePicks: NSObject {
    nonisolated private static let log = Logger(
      subsystem: "app.cogwheel.conduit", category: "native-chat-page")

    /// The picked files' paths and names, whether they are photos, and the
    /// token the app opened the picker with.
    var onPicked: ((_ paths: [String], _ names: [String], _ images: Bool, _ token: Int) -> Void)?
    /// How many picked files could not be copied for the app: left out of
    /// what `onPicked` hands on.
    var onNotCopied: ((Int) -> Void)?
    /// The open picker's token. Each picker reads it once, as it reports its
    /// pick and before it goes: what it picked may finish loading after
    /// another picker has opened with a token of its own.
    private var token = 0

    func present(_ picker: ChatPicker, token: Int, from page: UIViewController) {
      self.token = token
      switch picker {
      case .photos:
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let controller = PHPickerViewController(configuration: configuration)
        controller.delegate = self
        page.present(controller, animated: true)
      case .camera:
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
          // The standard page's camera fails as quietly (no camera).
          Self.log.notice("camera-unavailable")
          return
        }
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.delegate = self
        page.present(controller, animated: true)
      case .files(let extensions):
        let types = (extensions ?? []).compactMap { UTType(filenameExtension: $0) }
        let controller = UIDocumentPickerViewController(
          forOpeningContentTypes: types.isEmpty ? [.item] : types, asCopy: true)
        controller.allowsMultipleSelection = true
        controller.delegate = self
        page.present(controller, animated: true)
      }
    }

    /// Copies `file` into the staging folder under a fresh name ending in
    /// `name`; nil when it cannot.
    nonisolated static func stage(_ file: URL, name: String) -> URL? {
      do {
        let folder = StagedPicks.directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "_")
        let target = folder.appendingPathComponent("\(UUID().uuidString.lowercased())-\(safe)")
        try FileManager.default.copyItem(at: file, to: target)
        return target
      } catch {
        log.error("pick-copy-failed")
        return nil
      }
    }

    fileprivate func hand(_ staged: [(URL, String)], failed: Int, images: Bool, token: Int) {
      if failed > 0 { onNotCopied?(failed) }
      guard !staged.isEmpty else { return }
      guard let onPicked else {
        Self.discard(staged)
        return
      }
      onPicked(staged.map(\.0.path), staged.map(\.1), images, token)
    }

    /// Gives `staged` to `picks`, or, with no one left to take them (the
    /// page went while they loaded), removes the copies: none stays on disk.
    nonisolated static func deliver(
      _ staged: [(URL, String)], failed: Int, to picks: NativePicks?, images: Bool, token: Int
    ) {
      // Weakly across the hop: the page's picks live only as long as it.
      DispatchQueue.main.async { [weak picks] in
        MainActor.assumeIsolated {
          if let picks {
            picks.hand(staged, failed: failed, images: images, token: token)
          } else {
            discard(staged)
          }
        }
      }
    }

    nonisolated static func discard(_ staged: [(URL, String)]) {
      for (copy, _) in staged { try? FileManager.default.removeItem(at: copy) }
    }
  }

  extension NativePicks: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
      let token = self.token
      picker.dismiss(animated: true)
      guard !results.isEmpty else { return }
      let group = DispatchGroup()
      let lock = NSLock()
      var staged: [(Int, URL, String)] = []
      var failed = 0
      for (index, result) in results.enumerated() {
        let provider = result.itemProvider
        // The photo as it is stored (a HEIC stays one): the app converts it
        // as it converts its own picker's.
        let type =
          provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
          ?? UTType.image.identifier
        let suggested = provider.suggestedName
        group.enter()
        provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
          defer { group.leave() }
          // Valid only inside this callback: copied here.
          let ext =
            url.map { $0.pathExtension.isEmpty ? nil : $0.pathExtension }
            .flatMap { $0 } ?? (UTType(type)?.preferredFilenameExtension ?? "jpg")
          let base = suggested.map { ($0 as NSString).deletingPathExtension } ?? "photo"
          let name = "\(base).\(ext)"
          let copy = url.flatMap { NativePicks.stage($0, name: name) }
          lock.lock()
          if let copy { staged.append((index, copy, name)) } else { failed += 1 }
          lock.unlock()
        }
      }
      group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
        let ordered = staged.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        NativePicks.deliver(ordered, failed: failed, to: self, images: true, token: token)
      }
    }
  }

  extension NativePicks: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerController(
      _ picker: UIImagePickerController,
      didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
      let token = self.token
      picker.dismiss(animated: true)
      guard let image = info[.originalImage] as? UIImage else { return }
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.dateFormat = "yyyyMMdd_HHmmss"
      let name = "photo_\(formatter.string(from: Date())).jpg"
      // Written at once and let go: the camera's image is a decoded bitmap.
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        var staged: [(URL, String)] = []
        if let data = image.jpegData(compressionQuality: 0.9) {
          let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(UUID().uuidString).jpg")
          if (try? data.write(to: temporary)) != nil {
            if let copy = NativePicks.stage(temporary, name: name) { staged.append((copy, name)) }
            try? FileManager.default.removeItem(at: temporary)
          }
        }
        NativePicks.deliver(
          staged, failed: staged.isEmpty ? 1 : 0, to: self, images: true, token: token)
      }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
      picker.dismiss(animated: true)
    }
  }

  extension NativePicks: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      let token = self.token
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        var staged: [(URL, String)] = []
        for url in urls {
          let name = url.lastPathComponent
          if let copy = NativePicks.stage(url, name: name) { staged.append((copy, name)) }
          // The picker's own copy (asCopy) is ours to remove.
          try? FileManager.default.removeItem(at: url)
        }
        NativePicks.deliver(
          staged, failed: urls.count - staged.count, to: self, images: false, token: token)
      }
    }
  }

  /// Thumbnails of local images, made by ImageIO at the size shown, off the
  /// main thread, kept by path: never the whole photo decoded.
  @MainActor
  final class ChipThumbnails {
    static let shared = ChipThumbnails()
    private let cache = NSCache<NSString, UIImage>()
    private var waiting: [String: [(UIImage?) -> Void]] = [:]
    /// What ImageIO could not read: not tried again on every redraw.
    private var unreadable: Set<String> = []

    func image(_ path: String, side: CGFloat, scale: CGFloat, done: @escaping (UIImage?) -> Void) {
      let key = "\(path)#\(Int(side * scale))"
      if let image = cache.object(forKey: key as NSString) {
        done(image)
        return
      }
      if unreadable.contains(key) {
        done(nil)
        return
      }
      if waiting[key] != nil {
        waiting[key]?.append(done)
        return
      }
      waiting[key] = [done]
      let pixels = side * scale
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        var image: UIImage?
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) {
          let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
          ]
          if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            image = UIImage(cgImage: thumbnail, scale: scale, orientation: .up)
          }
        }
        DispatchQueue.main.async {
          guard let self else { return }
          if let image {
            self.cache.setObject(image, forKey: key as NSString)
          } else {
            self.unreadable.insert(key)
          }
          let callbacks = self.waiting.removeValue(forKey: key) ?? []
          for callback in callbacks { callback(image) }
        }
      }
    }
  }

  /// Inside the composer's pill, above its text: the switches that are on
  /// (web search, a tool…), each turned off by a tap, and the tray's files
  /// and context as removable chips, as T3 Code's strip.
  final class ComposerTrayStrip: UIView {
    var onRemove: ((String) -> Void)?
    var onSwitchOff: ((String) -> Void)?
    /// A failed item's words, said when it is tapped.
    var onShowError: ((String) -> Void)?

    static let chipSide = CGFloat(ChipSize.side)

    /// A file chip's name size: the caption text style as the person's text
    /// size scales it, capped (`ChipSize`).
    static func caption(_ traits: UITraitCollection) -> CGFloat {
      CGFloat(
        ChipSize.caption(
          Double(UIFontMetrics(forTextStyle: .caption2).scaledValue(for: 11, compatibleWith: traits))))
    }

    private var chipsHeight: NSLayoutConstraint!
    private let stack = UIStackView()
    private let switchesScroll = UIScrollView()
    private let switchesRow = UIStackView()
    private let chipsScroll = UIScrollView()
    private let chipsRow = UIStackView()
    private var shownTray: [ChatPageFacts.TrayItem] = []
    private var shownSwitches: [ChatPageFacts.ActiveSwitch] = []
    private var shownLanguage: String??

    var isEmpty: Bool { shownTray.isEmpty && shownSwitches.isEmpty }

    override init(frame: CGRect) {
      super.init(frame: frame)
      stack.axis = .vertical
      stack.spacing = 8
      for (scroll, row) in [(switchesScroll, switchesRow), (chipsScroll, chipsRow)] {
        scroll.showsHorizontalScrollIndicator = false
        row.axis = .horizontal
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
          row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
          row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
          row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
          row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
          row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        stack.addArrangedSubview(scroll)
        scroll.isHidden = true
      }
      switchesRow.spacing = 6
      chipsRow.spacing = CGFloat(ChipSize.spacing)
      chipsRow.isLayoutMarginsRelativeArrangement = true
      // Room above the chips for Remove, which sits on their corner.
      chipsRow.directionalLayoutMargins = NSDirectionalEdgeInsets(
        top: CGFloat(ChipSize.rowTop), leading: 0, bottom: 0, trailing: CGFloat(ChipSize.rowTrailing))
      // Chips of different heights line up at the top, under their Remove.
      chipsRow.alignment = .top
      chipsHeight = chipsScroll.heightAnchor.constraint(
        equalToConstant: Self.chipSide + CGFloat(ChipSize.rowTop))
      chipsHeight.isActive = true
      switchesScroll.heightAnchor.constraint(equalToConstant: 44).isActive = true
      stack.translatesAutoresizingMaskIntoConstraints = false
      addSubview(stack)
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        stack.topAnchor.constraint(equalTo: topAnchor),
        stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Draws `tray` and `switches`; nothing when they are what it shows.
    func show(tray: [ChatPageFacts.TrayItem], switches: [ChatPageFacts.ActiveSwitch], strings: ConduitStrings) {
      if tray == shownTray, switches == shownSwitches, shownLanguage == .some(strings.localization) {
        return
      }
      let grew = tray.count > shownTray.count
      let switchesChanged = switches != shownSwitches || shownLanguage != .some(strings.localization)
      shownTray = tray
      shownSwitches = switches
      shownLanguage = .some(strings.localization)

      if switchesChanged {
        for view in switchesRow.arrangedSubviews { view.removeFromSuperview() }
        for active in switches { switchesRow.addArrangedSubview(switchButton(active)) }
        switchesScroll.isHidden = switches.isEmpty
      }

      // Chips are kept by key, so an upload's progress redraws only its own.
      var byKey: [String: TrayChip] = [:]
      for case let chip as TrayChip in chipsRow.arrangedSubviews { byKey[chip.item.key] = chip }
      for view in chipsRow.arrangedSubviews { chipsRow.removeArrangedSubview(view) }
      for item in tray {
        let chip = byKey.removeValue(forKey: item.key) ?? TrayChip()
        chip.onRemove = { [weak self] key in self?.onRemove?(key) }
        chip.onShowError = { [weak self] words in self?.onShowError?(words) }
        chip.onFaceChanged = { [weak self] in self?.fitRow() }
        chip.show(item, strings: strings)
        chipsRow.addArrangedSubview(chip)
      }
      for chip in byKey.values { chip.removeFromSuperview() }
      chipsScroll.isHidden = tray.isEmpty
      fitRow()
      // A group named for what it holds, not for its first chip.
      chipsScroll.accessibilityContainerType = .semanticGroup
      chipsScroll.accessibilityLabel = strings.attachments
      if grew {
        chipsScroll.layoutIfNeeded()
        let end = max(0, chipsScroll.contentSize.width - chipsScroll.bounds.width)
        chipsScroll.setContentOffset(CGPoint(x: end, y: 0), animated: false)
      }
      superview?.setNeedsLayout()
    }

    /// One row, as tall as its tallest chip at this text size.
    private func fitRow() {
      let height =
        CGFloat(
          ChipSize.rowHeight(
            images: chipsRow.arrangedSubviews.compactMap { ($0 as? TrayChip)?.showsPreview },
            caption: Double(Self.caption(traitCollection))))
        + CGFloat(ChipSize.rowTop)
      guard chipsHeight.constant != height else { return }
      chipsHeight.constant = height
      superview?.setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { fitRow() }
    }

    private func switchButton(_ active: ChatPageFacts.ActiveSwitch) -> UIButton {
      var configuration = UIButton.Configuration.gray()
      configuration.cornerStyle = .capsule
      configuration.image = UIImage(systemName: active.symbol)
      configuration.imagePadding = 4
      configuration.title = active.label
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = UIFont.preferredFont(forTextStyle: .footnote)
        return attributes
      }
      configuration.titleLineBreakMode = .byTruncatingTail
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
      let button = UIButton(configuration: configuration)
      button.tintColor = .label
      // On, and a tap turns it off.
      button.accessibilityTraits = [.button, .selected]
      let id = active.id
      button.addAction(UIAction { [weak self] _ in self?.onSwitchOff?(id) }, for: .primaryActionTriggered)
      return button
    }
  }

  /// One tray item: a thumbnail or a symbol with its name, its state, and
  /// Remove at the corner.
  private final class TrayChip: UIView {
    var onRemove: ((String) -> Void)?
    var onShowError: ((String) -> Void)?
    /// It changed between its preview and its name: its size did too.
    var onFaceChanged: (() -> Void)?
    private(set) var item = ChatPageFacts.TrayItem(key: "", name: "", status: .pending)
    /// A photo's preview has loaded and shows in place of its symbol and
    /// name; until then, and when it cannot load, they show.
    private(set) var showsPreview = false
    private let tile = UIView()
    private let thumbnail = UIImageView()
    private let symbol = UIImageView()
    private let name = UILabel()
    private let state = UIView()
    private let stateLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let remove = UIButton(type: .custom)
    private var language: String??
    private var width: NSLayoutConstraint!
    private var height: NSLayoutConstraint!

    override init(frame: CGRect) {
      super.init(frame: frame)
      let side = ComposerTrayStrip.chipSide
      tile.layer.cornerRadius = 16
      tile.layer.cornerCurve = .continuous
      tile.clipsToBounds = true
      tile.backgroundColor = .tertiarySystemFill
      tile.isUserInteractionEnabled = false
      thumbnail.contentMode = .scaleAspectFill
      thumbnail.clipsToBounds = true
      symbol.contentMode = .scaleAspectFit
      symbol.tintColor = .secondaryLabel
      symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
      // Grows with the text size (`fitSize`): for a file it is all that
      // says what the chip is.
      name.numberOfLines = 2
      name.textColor = .secondaryLabel
      name.textAlignment = .center
      name.lineBreakMode = .byTruncatingMiddle
      state.backgroundColor = UIColor(white: 0.1, alpha: 0.75)
      state.layer.cornerRadius = 9
      stateLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
      stateLabel.textColor = .white
      spinner.hidesWhenStopped = true
      // A 22-point dark circle with a small cross, inside a 44-point target.
      var configuration = UIButton.Configuration.plain()
      configuration.image = UIImage(
        systemName: "xmark",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
      configuration.baseForegroundColor = .white
      configuration.background.backgroundColor = UIColor(white: 0.1, alpha: 0.85)
      configuration.background.cornerRadius = 11
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 6.5, leading: 6.5, bottom: 6.5, trailing: 6.5)
      let disc = UIButton(configuration: configuration)
      disc.isUserInteractionEnabled = false
      disc.translatesAutoresizingMaskIntoConstraints = false
      remove.addSubview(disc)
      remove.isAccessibilityElement = false
      remove.addAction(
        UIAction { [weak self] _ in
          guard let self else { return }
          self.onRemove?(self.item.key)
        }, for: .primaryActionTriggered)

      for view in [tile, thumbnail, symbol, name, state, stateLabel, spinner, remove] as [UIView] {
        view.translatesAutoresizingMaskIntoConstraints = false
      }
      addSubview(tile)
      tile.addSubview(thumbnail)
      tile.addSubview(symbol)
      tile.addSubview(name)
      tile.addSubview(spinner)
      tile.addSubview(state)
      state.addSubview(stateLabel)
      addSubview(remove)
      width = widthAnchor.constraint(equalToConstant: side)
      height = heightAnchor.constraint(equalToConstant: side)
      NSLayoutConstraint.activate([
        width,
        height,
        tile.leadingAnchor.constraint(equalTo: leadingAnchor),
        tile.trailingAnchor.constraint(equalTo: trailingAnchor),
        tile.topAnchor.constraint(equalTo: topAnchor),
        tile.bottomAnchor.constraint(equalTo: bottomAnchor),
        thumbnail.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
        thumbnail.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
        thumbnail.topAnchor.constraint(equalTo: tile.topAnchor),
        thumbnail.bottomAnchor.constraint(equalTo: tile.bottomAnchor),
        symbol.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
        symbol.topAnchor.constraint(equalTo: tile.topAnchor, constant: CGFloat(ChipSize.top)),
        symbol.heightAnchor.constraint(equalToConstant: CGFloat(ChipSize.symbol)),
        name.topAnchor.constraint(
          greaterThanOrEqualTo: symbol.bottomAnchor, constant: CGFloat(ChipSize.gap)),
        name.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 6),
        name.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -6),
        name.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -8),
        spinner.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
        spinner.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
        state.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 5),
        state.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -5),
        state.heightAnchor.constraint(equalToConstant: 18),
        stateLabel.leadingAnchor.constraint(equalTo: state.leadingAnchor, constant: 6),
        stateLabel.trailingAnchor.constraint(equalTo: state.trailingAnchor, constant: -6),
        stateLabel.centerYAnchor.constraint(equalTo: state.centerYAnchor),
        remove.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -CGFloat(ChipSize.removeInset)),
        remove.centerYAnchor.constraint(equalTo: topAnchor, constant: CGFloat(ChipSize.removeInset)),
        remove.widthAnchor.constraint(equalToConstant: 44),
        remove.heightAnchor.constraint(equalToConstant: 44),
        disc.centerXAnchor.constraint(equalTo: remove.centerXAnchor),
        disc.centerYAnchor.constraint(equalTo: remove.centerYAnchor),
        disc.widthAnchor.constraint(equalToConstant: 22),
        disc.heightAnchor.constraint(equalToConstant: 22),
      ])
      isAccessibilityElement = true
      addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Remove's 44-point target reaches past the chip's corner.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      super.point(inside: point, with: event) || remove.frame.contains(point)
    }

    /// A photo keeps its side; a file's chip grows with its name's size.
    private func fitSize() {
      let caption = ComposerTrayStrip.caption(traitCollection)
      let font = UIFont.systemFont(ofSize: caption, weight: .medium)
      if name.font != font { name.font = font }
      let size = ChipSize.size(image: showsPreview, caption: Double(caption))
      if width.constant != CGFloat(size.width) { width.constant = CGFloat(size.width) }
      if height.constant != CGFloat(size.height) { height.constant = CGFloat(size.height) }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { fitSize() }
    }

    @objc private func tapped() {
      if item.status == .failed, let error = item.error { onShowError?(error) }
    }

    func show(_ item: ChatPageFacts.TrayItem, strings: ConduitStrings) {
      let pathChanged = item.thumbnailPath != self.item.thumbnailPath
      self.item = item
      name.text = item.name
      symbol.image = UIImage(systemName: item.context ? "globe" : item.image ? "photo" : "doc")
      if pathChanged || item.thumbnailPath == nil { thumbnail.image = nil }
      showFace()
      if thumbnail.image == nil, let path = item.thumbnailPath {
        ChipThumbnails.shared.image(
          path, side: ComposerTrayStrip.chipSide, scale: max(traitCollection.displayScale, 2)
        ) { [weak self] image in
          guard let self, self.item.thumbnailPath == path, let image else { return }
          self.thumbnail.image = image
          self.showFace()
        }
      }
      let status: String?
      switch item.status {
      case .pending:
        spinner.startAnimating()
        state.isHidden = true
        status = strings.nativeChatPageAttachmentWaiting
      case .uploading:
        spinner.stopAnimating()
        let percent = Self.percent(item.progress ?? 0, language: strings.localization)
        stateLabel.text = "↑ \(percent)"
        state.isHidden = false
        status = "\(strings.nativeChatPageAttachmentUploading), \(percent)"
      case .completed:
        spinner.stopAnimating()
        state.isHidden = true
        status = nil
      case .failed:
        spinner.stopAnimating()
        stateLabel.text = "!"
        state.isHidden = false
        status = item.error
      }
      tile.layer.borderWidth = item.status == .failed ? 2 : 0
      tile.layer.borderColor = UIColor.systemRed.cgColor
      // One kind of element for every chip: what it is and its name, its
      // state as the value (a failed one's words), Remove as an action.
      let kind = item.context ? strings.attachmentLabel : item.image ? strings.photo : strings.file
      accessibilityLabel = "\(kind), \(item.name)"
      accessibilityValue = status
      accessibilityTraits = .none
      if language != .some(strings.localization) {
        language = .some(strings.localization)
        accessibilityCustomActions = [
          UIAccessibilityCustomAction(name: strings.nativeChatPageRemoveAttachment) { [weak self] _ in
            guard let self else { return false }
            self.onRemove?(self.item.key)
            return true
          }
        ]
      }
    }

    /// The preview once it has loaded, else the symbol and the name.
    private func showFace() {
      let preview = thumbnail.image != nil
      name.isHidden = preview
      symbol.isHidden = preview
      thumbnail.isHidden = !preview
      let changed = preview != showsPreview
      showsPreview = preview
      fitSize()
      if changed { onFaceChanged?() }
    }

    static func percent(_ value: Int, language: String?) -> String {
      let formatter = NumberFormatter()
      formatter.numberStyle = .percent
      if let language { formatter.locale = Locale(identifier: language) }
      return formatter.string(from: NSNumber(value: Double(value) / 100)) ?? "\(value)%"
    }
  }
#endif
