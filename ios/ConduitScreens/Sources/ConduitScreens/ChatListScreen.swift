#if os(iOS)
  import Combine
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import UIKit
  import os

  /// The chat list as the native drawer shows it: its rows in a
  /// `UICollectionView` with list cells (measured against SwiftUI's `List`
  /// on a phone with about a thousand chats: less memory and no stutter),
  /// under a bar with the profile button and New Chat.
  @MainActor
  public enum ChatListScreen {
    /// The drawer's content, talking to the host through `client` (nil:
    /// there is no client, and it says it cannot load), and the model, which
    /// the host tells what Flutter shows. Picking something hands it to
    /// Flutter through `drawer`. `signposter` takes the model's and the
    /// view's intervals (`model.apply`, `view.apply`), for measuring.
    public static func make(
      client: ScreenHostClient?,
      drawer: NativeDrawerController,
      shown: DrawerShown,
      signposter: OSSignposter = .disabled
    ) -> (UIViewController, ChatListModel) {
      let model = ChatListModel(client: client, shown: shown, signposter: signposter)
      model.handOff = { [weak drawer] request in await drawer?.perform(request) ?? .failed }
      let list = ChatListViewController(model: model, applied: ViewApplySignpost(signposter))
      let navigation = UINavigationController(rootViewController: list)
      // The app may be set to light or dark whatever the system is.
      model.onAppearance = { [weak navigation] appearance in
        navigation?.overrideUserInterfaceStyle =
          switch appearance.style {
          case .light: .light
          case .dark: .dark
          case .system: .unspecified
          }
      }
      return (navigation, model)
    }
  }

  /// `view.apply`: from a change the view takes to the end of the run loop
  /// turn that draws it, Core Animation's commit included. One interval per
  /// turn, however many changes it takes.
  @MainActor
  final class ViewApplySignpost {
    private let signposter: OSSignposter
    private var open: OSSignpostIntervalState?

    init(_ signposter: OSSignposter) { self.signposter = signposter }

    func begin() {
      guard signposter.isEnabled, open == nil else { return }
      open = signposter.beginInterval("view.apply", id: signposter.makeSignpostID())
      // Last of the observers that run before the main run loop sleeps,
      // after the commit that lays out and draws.
      let observer = CFRunLoopObserverCreateWithHandler(
        nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
      ) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.end() }
      }
      CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func end() {
      guard let open else { return }
      self.open = nil
      signposter.endInterval("view.apply", open)
    }
  }

  private final class ChatListViewController: UIViewController, UICollectionViewDelegate {
    private let model: ChatListModel
    private let applied: ViewApplySignpost
    private var watching: Set<AnyCancellable> = []
    private var dataSource: UICollectionViewDiffableDataSource<ChatListSection.Kind, String>!
    private var collectionView: UICollectionView!
    private var shownKinds: [ChatListSection.Kind] = []
    private var colors: ChatListColors
    private let syncBar = UIProgressView(progressViewStyle: .bar)
    private let status = UIActivityIndicatorView(style: .medium)
    private let failed = UIStackView()
    private let failedLabel = UILabel()
    private let retry = UIButton(configuration: .bordered())

    init(model: ChatListModel, applied: ViewApplySignpost) {
      self.model = model
      self.applied = applied
      colors = ChatListColors(model.palette)
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      // The drawer went: a run of hidden pages under way asks for no more.
      model.stopPaging()
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      navigationItem.largeTitleDisplayMode = .never
      let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
        var list = UICollectionLayoutListConfiguration(appearance: .plain)
        list.showsSeparators = false
        list.backgroundColor = .clear
        let kind = self.flatMap { index < $0.shownKinds.count ? $0.shownKinds[index] : nil }
        list.headerMode = kind?.collapsible == true ? .firstItemInSection : .none
        return .list(using: list, layoutEnvironment: environment)
      }
      collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.delegate = self
      let refresh = UIRefreshControl()
      refresh.addAction(
        UIAction { [weak self, weak refresh] _ in
          guard let self else { return }
          Task {
            await self.model.refresh()
            refresh?.endRefreshing()
          }
        }, for: .valueChanged)
      collectionView.refreshControl = refresh
      view.addSubview(collectionView)

      let cell = UICollectionView.CellRegistration<ChatListCell, String> {
        [weak self] cell, _, id in
        guard let self, let row = self.model.row(id) else { return }
        cell.show(row, strings: self.model.strings, colors: self.colors, model: self.model)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }

      syncBar.translatesAutoresizingMaskIntoConstraints = false
      syncBar.isHidden = true
      view.addSubview(syncBar)

      status.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(status)
      failedLabel.numberOfLines = 0
      failedLabel.textAlignment = .center
      failedLabel.font = .preferredFont(forTextStyle: .body)
      failedLabel.adjustsFontForContentSizeCategory = true
      retry.addAction(UIAction { [weak model] _ in model?.retry() }, for: .primaryActionTriggered)
      failed.axis = .vertical
      failed.spacing = 12
      failed.alignment = .center
      failed.addArrangedSubview(failedLabel)
      failed.addArrangedSubview(retry)
      failed.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(failed)
      NSLayoutConstraint.activate([
        syncBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        syncBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        syncBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        status.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        failed.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        failed.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        failed.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      ])

      // `$sections` tells the new rows before they are set, with the
      // model's rows by id already new.
      model.$sections
        .sink { [weak self] sections in self?.apply(sections) }
        .store(in: &watching)
      model.$sync
        .sink { [weak self] sync in self?.showSync(sync) }
        .store(in: &watching)
      model.$palette
        .combineLatest(model.$strings)
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in self?.restyle() }
        .store(in: &watching)
      model.objectWillChange
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.showContent() }
        .store(in: &watching)
      restyle()
    }

    /// The app's palette and language, now and as they change.
    private func restyle() {
      let strings = model.strings
      colors = ChatListColors(model.palette)
      view.backgroundColor = colors.background
      view.tintColor = colors.primary
      navigationController?.navigationBar.tintColor = colors.foreground
      title = strings.sidebarChatsTab
      let settings = UIBarButtonItem(
        image: UIImage(systemName: "person.crop.circle"),
        primaryAction: UIAction { [weak model] _ in
          guard let model else { return }
          Task { await model.openSettings() }
        })
      settings.accessibilityLabel = strings.settingsTitle
      let newChat = UIBarButtonItem(
        image: UIImage(systemName: "square.and.pencil"),
        primaryAction: UIAction { [weak model] _ in
          guard let model else { return }
          Task { await model.newChat() }
        })
      newChat.accessibilityLabel = strings.newChat
      navigationItem.leftBarButtonItem = settings
      navigationItem.rightBarButtonItem = newChat
      failedLabel.text = strings.failedToLoadChats
      failedLabel.textColor = colors.secondary
      retry.setTitle(strings.retry, for: .normal)
      syncBar.progressTintColor = colors.primary
      syncBar.accessibilityLabel = strings.sidebarSyncingChats
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
      showContent()
    }

    /// Timed as a view change too.
    private func showContent() {
      applied.begin()
      let content = model.content
      collectionView.isHidden = content != .rows
      if content == .loading { status.startAnimating() } else { status.stopAnimating() }
      switch content {
      case .failed, .unreachable(canRetry: true):
        failed.isHidden = false
        retry.isHidden = false
      case .unreachable(canRetry: false):
        failed.isHidden = false
        retry.isHidden = true
      default:
        failed.isHidden = true
      }
    }

    /// Flutter's sidebar shows a bar while a sync runs, with its progress
    /// where the engine knows it.
    private func showSync(_ sync: SyncState?) {
      guard let sync, sync.running else {
        syncBar.isHidden = true
        return
      }
      syncBar.isHidden = false
      let progress = sync.progress ?? 0.08
      syncBar.setProgress(Float(progress), animated: false)
      syncBar.accessibilityValue = sync.progress.map {
        NumberFormatter.localizedString(from: NSNumber(value: $0), number: .percent)
      }
    }

    private func apply(_ sections: [ChatListSection]) {
      applied.begin()
      shownKinds = sections.map(\.kind)
      var snapshot = NSDiffableDataSourceSnapshot<ChatListSection.Kind, String>()
      for section in sections {
        snapshot.appendSections([section.kind])
        snapshot.appendItems(section.rows.map(\.id), toSection: section.kind)
      }
      let shown = Set(dataSource.snapshot().itemIdentifiers)
      let redrawn = model.changedRows.filter { shown.contains($0) }
      if !redrawn.isEmpty { snapshot.reconfigureItems(Array(redrawn)) }
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath)
      -> Bool
    {
      guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
      switch model.row(id) {
      case .empty?, .folderLoading?, nil: return false
      default: return true
      }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: true)
      guard let id = dataSource.itemIdentifier(for: indexPath), let row = model.row(id) else {
        return
      }
      let model = model
      switch row {
      case .chat(let line): Task { await model.open(chat: line.chat.id) }
      case .folder(let folder, _, _, _): Task { await model.openFolder(folder.id) }
      case .destination(let name, _): Task { await model.openDestination(name) }
      case .header(let kind, _): model.toggleSection(kind)
      case .folderLoading, .empty: break
      }
    }

    func collectionView(
      _ collectionView: UICollectionView,
      willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
      let model = model
      Task { await model.rowAppeared(id) }
    }
  }

  /// The colours the cells draw with, made once per palette.
  private struct ChatListColors {
    let background: UIColor
    let foreground: UIColor
    let secondary: UIColor
    let muted: UIColor
    let warning: UIColor
    let primary: UIColor
    /// The open chat's, folder page's or destination's row, as the
    /// sidebar's selected row.
    let selected: UIColor

    init(_ palette: ConduitPalette) {
      background = palette.uiColor(.background)
      foreground = palette.uiColor(.foreground)
      secondary = palette.uiColor(.textSecondaryTone)
      muted = palette.uiColor(.muted)
      warning = palette.uiColor(.statusWarning60)
      primary = palette.uiColor(.primary)
      selected = palette.uiColor(.overlayMedium)
    }
  }

  /// A row as a list cell, in UIKit content configurations and accessories,
  /// laid out again whenever the text size or its state changes.
  private final class ChatListCell: UICollectionViewListCell {
    private var row: ChatListRow?
    private var strings = ConduitStrings(languageTag: nil)
    private var colors: ChatListColors?
    private weak var model: ChatListModel?

    private lazy var spinner = UIActivityIndicatorView(style: .medium)
    private lazy var hand = UIImageView(image: UIImage(systemName: "hand.raised.fill"))
    private lazy var pin = UIImageView(image: UIImage(systemName: "pin.fill"))
    /// A header's chevron: the folder rows' disclosure button, drawn the
    /// same way in both states, which the header's own tap toggles.
    private lazy var chevron: UIButton = {
      let button = DisclosureButton(type: .system)
      button.isUserInteractionEnabled = false
      return button
    }()
    private lazy var badge = BadgeLabel()
    private lazy var disclosure: UIButton = {
      let button = DisclosureButton(type: .system)
      button.addAction(
        UIAction { [weak self] _ in
          guard let self, case .folder(let folder, _, _, _)? = self.row else { return }
          self.model?.toggleFolder(folder.id)
        }, for: .primaryActionTriggered)
      return button
    }()
    /// What ends a row, in the Flutter sidebar's order: a badge, then the
    /// pin, then the spinner or the raised hand, or a folder's chevron. One
    /// accessory, so the order cannot change.
    private lazy var marks = MarkRow()
    /// A folder row's own element for VoiceOver, beside its disclosure
    /// button: activating it opens the folder page, as a tap does.
    private lazy var folderElement = ActivatingElement(accessibilityContainer: self)

    static let indent: CGFloat = 16

    func show(_ row: ChatListRow, strings: ConduitStrings, colors: ChatListColors, model: ChatListModel)
    {
      self.row = row
      self.strings = strings
      self.colors = colors
      self.model = model
      setNeedsUpdateConfiguration()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      if case .folder? = row {
        let button = disclosure.convert(disclosure.bounds, to: self)
        var frame = bounds
        if effectiveUserInterfaceLayoutDirection == .rightToLeft {
          frame.origin.x = button.maxX
          frame.size.width = bounds.width - button.maxX
        } else {
          frame.size.width = button.minX
        }
        folderElement.accessibilityFrameInContainerSpace = frame
      }
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
      guard let row, let colors else { return }
      let traits = state.traitCollection
      var content = UIListContentConfiguration.cell()
      content.textProperties.color = colors.foreground
      content.textProperties.font = .preferredFont(forTextStyle: .body, compatibleWith: traits)
      // One line with the tail cut, as the Flutter sidebar's rows; the whole
      // title is the row's accessibility label.
      content.textProperties.numberOfLines = 1
      content.textProperties.lineBreakMode = .byTruncatingTail
      var trailing: [UIView] = []
      var leading: [UIView] = []
      var depth = 0
      var leadingInset: CGFloat = 0
      var selected = false
      spinner.stopAnimating()
      badge.colors = colors
      // The row speaks for itself; its symbols, badges and spinner are
      // drawn for the eye only.
      isAccessibilityElement = true
      accessibilityElements = nil
      contentView.accessibilityElementsHidden = true
      marks.accessibilityElementsHidden = true
      accessibilityTraits = .button
      accessibilityValue = nil
      Self.setExpanded(nil, on: self)

      switch row {
      case .chat(let line):
        selected = line.selected
        depth = line.depth
        let chat = line.chat
        content.text = chat.title.isEmpty ? strings.untitled : chat.title
        if line.unread { content.textProperties.font = content.textProperties.font.bold() }
        // The dot leads the title, and keeps its place when read so titles
        // share an edge.
        let dot = UIFontMetrics(forTextStyle: .body).scaledValue(for: 8, compatibleWith: traits)
        content.image = UIImage(systemName: "circle.fill")
        content.imageProperties.maximumSize = CGSize(width: dot, height: dot)
        content.imageProperties.reservedLayoutSize = CGSize(width: dot, height: dot)
        content.imageProperties.tintColor = line.unread ? colors.foreground : .clear
        if chat.onDevice {
          badge.text = strings.onDevice
          trailing.append(badge)
        }
        if line.showsPin {
          pin.tintColor = colors.secondary
          trailing.append(pin)
        }
        if chat.awaitingApproval, !line.opening {
          hand.tintColor = colors.warning
          trailing.append(hand)
        } else if chat.answering || line.opening {
          spinner.startAnimating()
          trailing.append(spinner)
        }
        accessibilityLabel = spoken(line)
        if selected { accessibilityTraits.insert(.selected) }

      case .folder(let folder, let folderDepth, let open, let isShown):
        selected = isShown
        depth = folderDepth
        content.text = folder.name
        content.textProperties.color = isShown ? colors.foreground : colors.secondary
        content.image = Self.folderImage(folder.icon, open: open)
        content.imageProperties.tintColor = isShown ? colors.foreground : colors.secondary
        if folder.shared {
          badge.text = strings.sharedBadge
          trailing.append(badge)
        }
        disclosure.setImage(UIImage(systemName: open ? "chevron.down" : "chevron.forward"), for: .normal)
        disclosure.tintColor = colors.secondary
        disclosure.accessibilityLabel = folder.name
        Self.setExpanded(open, on: disclosure, strings: strings)
        trailing.append(disclosure)
        folderElement.accessibilityLabel =
          folder.shared ? "\(folder.name), \(strings.sharedBadge)" : folder.name
        folderElement.accessibilityTraits = isShown ? [.button, .selected] : .button
        folderElement.onActivate = { [weak self] in
          guard let model = self?.model else { return }
          Task { await model.openFolder(folder.id) }
        }
        isAccessibilityElement = false
        accessibilityElements = [folderElement, disclosure]

      case .folderLoading(_, let loadingDepth):
        // Indented as a chat in the folder would be; the spinner says it is
        // in progress.
        leadingInset = CGFloat(loadingDepth) * Self.indent
        spinner.startAnimating()
        leading.append(spinner)
        isAccessibilityElement = false

      case .destination(let name, let isShown):
        selected = isShown
        content.text = destinationLabel(name)
        content.image = UIImage(systemName: Self.destinationSymbol(name))
        content.imageProperties.tintColor = colors.foreground
        accessibilityLabel = content.text
        if isShown { accessibilityTraits.insert(.selected) }

      case .header(let kind, let open):
        if #available(iOS 18, *) {
          content = UIListContentConfiguration.header()
        } else {
          content = UIListContentConfiguration.plainHeader()
        }
        content.text = sectionTitle(kind)
        content.textProperties.color = colors.secondary
        content.textProperties.numberOfLines = 1
        chevron.setImage(UIImage(systemName: open ? "chevron.down" : "chevron.forward"), for: .normal)
        chevron.tintColor = colors.secondary
        trailing.append(chevron)
        accessibilityLabel = content.text
        accessibilityTraits = [.header, .button]
        Self.setExpanded(open, on: self, strings: strings)

      case .empty:
        content.text = strings.noConversationsYet
        content.textProperties.color = colors.secondary
        content.textProperties.alignment = .center
        content.textProperties.numberOfLines = 0
        accessibilityLabel = content.text
        accessibilityTraits = .staticText
      }

      // The tree's depth, as the Flutter sidebar indents children and their
      // chats; the cell's own indentation level is not kept by the list.
      content.directionalLayoutMargins.leading += CGFloat(depth) * Self.indent
      contentConfiguration = content
      var accessories: [UICellAccessory] = []
      if !leading.isEmpty {
        let row = MarkRow()
        row.items = leading
        row.leadingInset = leadingInset
        accessories.append(Self.accessory(row, placement: .leading()))
      }
      marks.items = trailing
      if !trailing.isEmpty {
        // A folder's chevron is its own element for VoiceOver.
        marks.accessibilityElementsHidden = !trailing.contains(disclosure)
        accessories.append(Self.accessory(marks, placement: .trailing()))
      }
      self.accessories = accessories

      var background = UIBackgroundConfiguration.listPlainCell().updated(for: state)
      if !state.isHighlighted {
        background.backgroundColor = selected ? colors.selected : .clear
      }
      background.cornerRadius = 10
      backgroundConfiguration = background
    }

    /// `row` as an accessory exactly its own size. By default a custom view
    /// accessory reserves the standard width and is measured by Auto Layout,
    /// which a view laid out by hand does not answer: a row wider than that
    /// (a badge, or a badge and a chevron) then ran past the cell's trailing
    /// margin while the title kept its room.
    private static func accessory(
      _ row: MarkRow, placement: UICellAccessory.Placement
    ) -> UICellAccessory {
      row.frame.size = row.intrinsicContentSize
      return .customView(
        configuration: .init(
          customView: row, placement: placement, reservedLayoutWidth: .actual,
          maintainsFixedSize: true))
    }

    private func spoken(_ line: ChatLine) -> String {
      let chat = line.chat
      var parts = [chat.title.isEmpty ? strings.untitled : chat.title]
      if line.unread { parts.append(strings.chatUnreadState) }
      if line.showsPin { parts.append(strings.pinned) }
      if chat.awaitingApproval {
        parts.append(strings.chatWaitingForApproval)
      } else if chat.answering {
        parts.append(strings.chatComparisonSlotResponding)
      }
      if chat.onDevice { parts.append(strings.onDevice) }
      return parts.joined(separator: ", ")
    }

    private func sectionTitle(_ kind: ChatListSection.Kind) -> String {
      switch kind {
      case .pinned: strings.pinned
      case .folders: strings.folders
      default: strings.recent
      }
    }

    private func destinationLabel(_ name: String) -> String {
      switch name {
      case "hermes": strings.sidebarHermesTab
      case "notes": strings.sidebarNotesTab
      case "terminal": strings.sidebarTerminalTab
      default: strings.sidebarChannelsTab
      }
    }

    /// The symbols the Flutter sidebar's tabs show on iOS.
    private static func destinationSymbol(_ name: String) -> String {
      switch name {
      case "hermes": "sparkles"
      case "notes": "doc.text"
      case "terminal": "terminal"
      default: "number"
      }
    }

    /// Says whether a header or folder is open: the system's own words from
    /// iOS 18, the app's before.
    private static func setExpanded(_ open: Bool?, on view: UIView, strings: ConduitStrings? = nil) {
      if #available(iOS 18, *) {
        view.accessibilityExpandedStatus =
          switch open {
          case true?: .expanded
          case false?: .collapsed
          case nil: .unsupported
          }
      } else if let open, let strings {
        view.accessibilityValue =
          open ? strings.chatListSectionExpanded : strings.chatListSectionCollapsed
      }
    }

    /// A folder's emoji, as the sidebar draws it, or the plain folder.
    private static func folderImage(_ icon: String?, open: Bool) -> UIImage? {
      guard let icon, !icon.isEmpty else {
        return UIImage(systemName: open ? "folder.fill" : "folder")
      }
      if let made = emoji[icon] { return made }
      let font = UIFont.systemFont(ofSize: 20)
      let size = (icon as NSString).size(withAttributes: [.font: font])
      let image = UIGraphicsImageRenderer(size: size).image { _ in
        (icon as NSString).draw(at: .zero, withAttributes: [.font: font])
      }
      if emoji.count > 64 { emoji.removeAll() }
      emoji[icon] = image
      return image
    }

    private static var emoji: [String: UIImage] = [:]
  }

  /// Views laid side by side in their order, leading to trailing, sized to
  /// what they show, for a cell's accessory.
  private final class MarkRow: UIView {
    var items: [UIView] = [] {
      didSet {
        for view in oldValue where !items.contains(view) { view.removeFromSuperview() }
        for view in items where view.superview !== self { addSubview(view) }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
      }
    }
    /// Room left before the first item.
    var leadingInset: CGFloat = 0 {
      didSet { invalidateIntrinsicContentSize() }
    }

    static let spacing: CGFloat = 8

    private func size(of view: UIView) -> CGSize {
      let size = view.intrinsicContentSize
      return CGSize(width: max(size.width, 0), height: max(size.height, 0))
    }

    override var intrinsicContentSize: CGSize {
      let sizes = items.map(size(of:))
      let width = sizes.map(\.width).reduce(0, +) + Self.spacing * CGFloat(max(sizes.count - 1, 0))
      return CGSize(width: leadingInset + width, height: sizes.map(\.height).max() ?? 0)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize { intrinsicContentSize }

    override func layoutSubviews() {
      super.layoutSubviews()
      let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
      var x = leadingInset
      for view in items {
        let size = size(of: view)
        let origin = rightToLeft ? bounds.width - x - size.width : x
        view.frame = CGRect(
          x: origin, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        x += size.width + Self.spacing
      }
    }
  }

  /// A small label on a tinted plate: "On device", "Shared", as the Flutter
  /// sidebar's badges. Read as part of its row, not on its own.
  private final class BadgeLabel: UILabel {
    var colors: ChatListColors? {
      didSet {
        textColor = colors?.secondary
        backgroundColor = colors?.muted
      }
    }

    private static let insets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)

    override init(frame: CGRect) {
      super.init(frame: frame)
      font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
        for: .systemFont(ofSize: 10, weight: .semibold))
      adjustsFontForContentSizeCategory = true
      layer.cornerRadius = 4
      layer.masksToBounds = true
      isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
      let size = super.intrinsicContentSize
      return CGSize(
        width: size.width + Self.insets.left + Self.insets.right,
        height: size.height + Self.insets.top + Self.insets.bottom)
    }

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: Self.insets)) }
  }

  /// A folder's disclosure button, with a full touch target.
  private final class DisclosureButton: UIButton {
    override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 44) }
  }

  /// An element VoiceOver activates by calling `onActivate`.
  private final class ActivatingElement: UIAccessibilityElement {
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
      onActivate?()
      return onActivate != nil
    }
  }

  extension UIFont {
    fileprivate func bold() -> UIFont {
      guard let descriptor = fontDescriptor.withSymbolicTraits(.traitBold) else { return self }
      return UIFont(descriptor: descriptor, size: 0)
    }
  }
#endif
