#if os(iOS)
  import Combine
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import UIKit
  import os

  /// The chat list as the native drawer shows it, drawn as the sliding
  /// Flutter sidebar is (`sidebar_page.dart`'s `_SlidingSidebarPage`): the
  /// rows scroll under a floating profile button at the top and New Chat at
  /// the bottom, each over a fade. The rows are a `UICollectionView`
  /// (measured against SwiftUI's `List` on a phone with about a thousand
  /// chats: less memory and no stutter).
  @MainActor
  public enum ChatListScreen {
    /// The drawer's content, talking to the host through `client` (nil:
    /// there is no client, and it says it cannot load). It follows what
    /// `drawer` is told Flutter shows, and hands what it is asked for to
    /// Flutter through it. `signposter` takes the model's and the view's
    /// intervals (`model.apply`, `view.apply`), for measuring. The switcher
    /// draws `historyIcons`, the Flutter tabs' marks, where given.
    public static func make(
      client: ScreenHostClient?,
      drawer: NativeDrawerController,
      signposter: OSSignposter = .disabled,
      historyIcons: (chats: UIImage?, hermes: UIImage?) = (nil, nil)
    ) -> UIViewController {
      let model = ChatListModel(client: client, shown: drawer.shown, signposter: signposter)
      model.handOff = { [weak drawer] request in await drawer?.perform(request) ?? .failed }
      // The Hermes history, behind the switcher.
      let history = SidebarHistory(shown: drawer.shown)
      history.onChoose = { [weak drawer] kind in drawer?.historyChosen(kind.rawValue) }
      let hermes = HermesSessionsModel(client: client, shownChatId: drawer.shown.chatId)
      hermes.shownRoomId = drawer.shown.roomId
      hermes.handOff = model.handOff
      // The pill that switches Hermes connections; a switch lists anew.
      let connections = HermesConnectionsModel(client: client)
      connections.onSwitching = { [weak hermes] in hermes?.connectionSwitching() }
      connections.onSwitched = { [weak hermes] in hermes?.connectionChanged() }
      drawer.onShown = { [weak model, weak hermes, weak history] shown in
        model?.shown = shown
        hermes?.shownChatId = shown.chatId
        hermes?.shownRoomId = shown.roomId
        history?.show(shown)
      }
      let list = ChatListViewController(
        model: model, applied: ViewApplySignpost(signposter),
        hermes: HermesHistoryPart(history: history, model: hermes, icons: historyIcons),
        connections: connections)
      // The app may be set to light or dark whatever the system is.
      model.onAppearance = { [weak list] appearance in
        list?.overrideUserInterfaceStyle = appearance.style.interfaceStyle
      }
      // The Archived row slides the archived chats into the panel. They page
      // into the list the app's sidebar shares, which Flutter leaves to them
      // while they show and sets back after.
      list.makeArchived = { [weak drawer, weak model] in
        drawer?.archivedShown(true)
        let archived = ArchivedChatsModel(client: client)
        archived.onExit = { exit in
          guard let model else { return }
          switch exit {
          case .openChat(let id): Task { await model.open(chat: id) }
          case .shareChat(let id): Task { await model.share(id) }
          }
        }
        return ArchivedListViewController(
          model: archived, chrome: .panel, shownChat: model?.shown.chatId)
      }
      list.archivedGone = { [weak drawer] in drawer?.archivedShown(false) }
      list.closeDrawer = { [weak drawer] in drawer?.close() }
      return list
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

  extension ScreenAppearance.Style {
    var interfaceStyle: UIUserInterfaceStyle {
      switch self {
      case .light: .light
      case .dark: .dark
      case .system: .unspecified
      }
    }
  }

  /// The sliding sidebar's measures, from the Flutter code that draws it.
  enum SidebarMetrics {
    /// The row's highlight inset from the panel's sides
    /// (`kConversationTileHorizontalGutter`) and from the rows above and
    /// below (`kConversationTileMargin`).
    static let gutter: CGFloat = 8
    static let rowGap: CGFloat = 1
    /// Where a row's content starts and its trailing marks end
    /// (`kSidebarRowContentInset`: the gutter and `kSidebarRowHorizontalPadding`).
    static let contentInset: CGFloat = 24
    /// A chat or destination row's least height inside its gaps
    /// (`kConversationTileMinHeight`), and a folder row's
    /// (`TouchTarget.listItem`).
    static let rowHeight: CGFloat = 44
    static let folderRowHeight: CGFloat = 48
    /// The highlight's corners (`AppBorderRadius.md`).
    static let highlightRadius: CGFloat = 12
    /// A row title (`AppTypography.sidebarTitleStyle`: the body size), and a
    /// section header's (`sidebarSectionHeaderStyle`: titleMedium, semibold).
    static let titleSize: CGFloat = 17
    static let headerSize: CGFloat = 15
    /// A section header's inset and spacing (`sidebar_section_header.dart`).
    static let headerInset: CGFloat = 16
    static let firstHeaderTop: CGFloat = 16
    static let headerTop: CGFloat = 20
    static let headerBottom: CGFloat = 4
    /// The header title's line (titleMedium's 1.33 line height on 15 pt).
    static let headerLine: CGFloat = 20
    /// A folder row's disclosure chevron: Flutter's compact icon button draws
    /// Cupertino's chevron at 16 pt (`IconSize.small`), a lighter, smaller
    /// stroke than SF's at that size; SF at 13 pt light draws it as large.
    static let disclosureSymbol: CGFloat = 13
    static let headerChevronColumn: CGFloat = 20
    /// The Folders header's New Folder symbol (`IconSize.small`).
    static let newFolderSymbol: CGFloat = 16
    static let headerChevronGap: CGFloat = 2
    /// A destination's symbol (`_SidebarDestinationGlyph`).
    static let destinationSymbol: CGFloat = 20
    static let destinationColumn: CGFloat = 24
    static let destinationGap: CGFloat = 12
    /// A folder's symbol (`IconSize.listItem`) and the gap after it.
    static let folderSymbol: CGFloat = 20
    static let folderGap: CGFloat = 8
    /// The unread dot (`kSidebarUnreadDotDiameter`) and the gaps between a
    /// row's parts (`Spacing.sm`).
    static let dot: CGFloat = 8
    static let gap: CGFloat = 8
    /// The floating chrome: 44 pt round buttons (`TouchTarget.minimum`) on
    /// a 44 pt bar (`kConduitCupertinoToolbarHeight`), 16 pt in from the
    /// sides (`Spacing.inputPadding`), at least 8 pt above the bottom
    /// (`_kSlidingSidebarBarMinimumBottomInset`), each over a fade 30 pt
    /// longer than it (`kConduitChromeFadeHeight`).
    static let button: CGFloat = 44
    static let bar: CGFloat = 44
    static let chromeInset: CGFloat = 16
    static let bottomGap: CGFloat = 8
    static let fade: CGFloat = 30
  }

  private final class ChatListViewController: UIViewController, UICollectionViewDelegate,
    UISearchTextFieldDelegate
  {
    private let model: ChatListModel
    private let applied: ViewApplySignpost
    private var watching: Set<AnyCancellable> = []
    private var dataSource: UICollectionViewDiffableDataSource<ChatListSection.Kind, String>!
    private var collectionView: UICollectionView!
    private var colors: ChatListColors
    private lazy var menus = ChatRowMenus(target: model, presenter: self)
    private let topFade = FadeView(edge: .top)
    private let bottomFade = FadeView(edge: .bottom)
    private let profile = RoundButton()
    private let searchButton = RoundButton()
    private let searchField = UISearchTextField()
    private let newChat = RoundButton()
    /// Makes the archived chats' panel, and is told once it has gone.
    var makeArchived: (() -> ArchivedListViewController)?
    var archivedGone: (() -> Void)?
    /// Closes the drawer, for Escape.
    var closeDrawer: (() -> Void)?
    private var archived: ArchivedListViewController?
    private let syncBar = UIProgressView(progressViewStyle: .bar)
    private let status = UIActivityIndicatorView(style: .medium)
    private let failed = UIStackView()
    private let failedLabel = UILabel()
    private let retry = UIButton(configuration: .bordered())
    /// The header of the first section of chats, which sits closer to the
    /// rows above it (`kSidebarFirstSectionTopSpacing`).
    private var firstHeader: String?
    /// The Hermes history and the switcher to it.
    private let hermes: HermesHistoryPart
    /// Hermes's connections, and the pill that switches between them.
    private let connections: HermesConnectionsModel
    private let connectionPill = HermesConnectionPill()

    init(
      model: ChatListModel, applied: ViewApplySignpost, hermes: HermesHistoryPart,
      connections: HermesConnectionsModel
    ) {
      self.model = model
      self.applied = applied
      colors = ChatListColors(model.palette)
      self.hermes = hermes
      self.connections = connections
      super.init(nibName: nil, bundle: nil)
    }

    private var hermesShowing: Bool { hermes.showing == .hermes }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func present(
      _ presented: UIViewController, animated: Bool, completion: (() -> Void)? = nil
    ) {
      recordOpened(presented)
      super.present(presented, animated: animated, completion: completion)
    }

    override func viewIsAppearing(_ animated: Bool) {
      super.viewIsAppearing(animated)
      appeared = true
      tellOnScreen()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      // The drawer went: a run of hidden pages under way asks for no more.
      model.stopPaging()
      appeared = false
      tellOnScreen()
    }

    /// In a window, and the scene it is in not in the background.
    private var appeared = false
    private var inFront = true

    @objc private func sceneChanged(_ note: Notification) {
      guard let scene = note.object as? UIScene, scene === view.window?.windowScene else { return }
      inFront = note.name != UIScene.didEnterBackgroundNotification
      tellOnScreen()
    }

    /// The Hermes history is on screen while the drawer is up, it shows and
    /// the app is in front: the rooms are followed only meanwhile.
    private func tellOnScreen() {
      hermes.model.onScreen = appeared && inFront && hermesShowing
    }

    /// How much of this view's end the keyboard covers.
    private var keyboardOverlap: CGFloat = 0

    @objc private func keyboardChanged(_ note: Notification) {
      guard
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
      else { return }
      let overlap = max(0, view.bounds.maxY - view.convert(end, from: nil).minY)
      guard overlap != keyboardOverlap else { return }
      keyboardOverlap = overlap
      view.setNeedsLayout()
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      NotificationCenter.default.addObserver(
        self, selector: #selector(keyboardChanged(_:)),
        name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
      for name in [UIScene.didEnterBackgroundNotification, UIScene.willEnterForegroundNotification] {
        NotificationCenter.default.addObserver(
          self, selector: #selector(sceneChanged(_:)), name: name, object: nil)
      }
      // A list layout; its cells would keep a least height of their own
      // (52 pt on iOS 26), which the row cell overrides to be as tall as its
      // content and no taller. No swipes: the drawer's sideways drag closes
      // it, as the Flutter sidebar's does, and Archive and Delete are in the
      // menu.
      var list = UICollectionLayoutListConfiguration(appearance: .plain)
      list.showsSeparators = false
      list.backgroundColor = .clear
      let layout = UICollectionViewCompositionalLayout.list(using: list)
      collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.contentInsetAdjustmentBehavior = .never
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
      // A list shorter than the view still pulls to refresh.
      collectionView.alwaysBounceVertical = true
      view.addSubview(collectionView)

      let cell = UICollectionView.CellRegistration<SidebarRowCell, String> {
        [weak self] cell, _, id in
        guard let self, let row = self.model.row(id) else { return }
        cell.show(
          row, first: id == self.firstHeader, strings: self.model.strings, colors: self.colors,
          model: self.model, menus: self.menus)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }

      for chrome in [topFade, bottomFade] { view.addSubview(chrome) }
      syncBar.isHidden = true
      syncBar.layer.cornerRadius = 1.5
      syncBar.clipsToBounds = true
      view.addSubview(syncBar)
      profile.addAction(
        UIAction { [weak model] _ in
          guard let model else { return }
          Task { await model.openSettings() }
        }, for: .primaryActionTriggered)
      newChat.addAction(
        UIAction { [weak self] _ in
          guard let self else { return }
          let (model, hermes) = (self.model, self.hermes.model)
          if self.hermesShowing {
            Task { await hermes.newChat() }
          } else {
            Task { await model.newChat() }
          }
        }, for: .primaryActionTriggered)
      searchButton.addAction(
        UIAction { [weak self] _ in self?.toggleSearch() }, for: .primaryActionTriggered)
      searchField.delegate = self
      searchField.isHidden = true
      searchField.returnKeyType = .search
      searchField.font = .preferredFont(forTextStyle: .body)
      searchField.adjustsFontForContentSizeCategory = true
      // The bar keeps its height: the field's text stops growing before it
      // would clip.
      searchField.maximumContentSizeCategory = .accessibilityMedium
      searchField.addAction(
        UIAction { [weak self] _ in
          guard let self else { return }
          let text = self.searchField.text ?? ""
          if self.hermesShowing { self.hermes.model.search(text) } else { self.model.search(text) }
        }, for: .editingChanged)
      view.addSubview(profile)
      view.addSubview(searchField)
      view.addSubview(searchButton)
      view.addSubview(newChat)
      view.addSubview(hermes.switcher)
      connectionPill.onChoose = { [weak connections] id in
        guard let connections else { return }
        Task { await connections.choose(id) }
      }
      connectionPill.isHidden = true
      view.addSubview(connectionPill)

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
      model.$profileImage
        .sink { [weak self] image in self?.showProfile(image) }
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
      model.$failure
        .compactMap { $0 }
        .receive(on: RunLoop.main)
        .sink { [weak self] failure in
          self?.menus.sayFailure(failure) { self?.model.failure = nil }
        }
        .store(in: &watching)
      model.$searchState.combineLatest(model.$searchRefusal)
        .map { ($0, $0 == .failed ? $1 : nil) }.removeDuplicates(by: ==)
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] state, refusal in self?.announce(state, refusal) }
        .store(in: &watching)
      connections.objectWillChange
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.showConnection() }
        .store(in: &watching)
      connections.$switchFailed
        .filter { $0 }
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.saySwitchFailed() }
        .store(in: &watching)
      hermes.attach(to: self, above: collectionView) { [weak self] in self?.historyChanged() }
      restyle()
      pickStatusBarList()
    }

    // MARK: Keyboard

    /// The drawer gives this list the keys while it shows; Flutter keeps
    /// its own shortcuts for the rest of the time.
    override var canBecomeFirstResponder: Bool { true }

    /// Flutter's shortcuts (`AppKeyboardShortcuts`), titled for the list
    /// that holding Command shows; Escape, untitled, stays out of it.
    override var keyCommands: [UIKeyCommand]? {
      let strings = model.strings
      var commands = [
        UIKeyCommand(
          title: strings.newChat, action: #selector(newChatKey), input: "n", modifierFlags: .command),
        UIKeyCommand(
          title: strings.searchConversations, action: #selector(searchKey), input: "k",
          modifierFlags: .command),
        UIKeyCommand(
          title: strings.settingsTitle, action: #selector(settingsKey), input: ",",
          modifierFlags: .command),
        UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapeKey)),
      ]
      for (index, tab) in hermes.history.tabs.enumerated() {
        let title =
          tab == SidebarHistory.Kind.chats.rawValue
          ? strings.sidebarChatsTab : SidebarRowCell.destinationLabel(tab, strings)
        commands.append(
          UIKeyCommand(
            title: title, action: #selector(tabKey(_:)), input: "\(index + 1)",
            modifierFlags: .command, propertyList: index))
      }
      return commands
    }

    @objc private func newChatKey() { perform(.newChat) }
    @objc private func searchKey() { perform(.search) }
    @objc private func settingsKey() { perform(.settings) }
    @objc private func escapeKey() { perform(.escape) }
    @objc private func tabKey(_ command: UIKeyCommand) {
      if let index = command.propertyList as? Int { perform(.tab(index)) }
    }

    private func perform(_ key: DrawerShortcut) {
      guard
        let action = hermes.history.shortcut(
          key, searchOpen: searchOpen, archivedShown: archived != nil)
      else { return }
      let (model, hermesModel) = (model, hermes.model)
      switch action {
      case .newChat(.hermes): Task { await hermesModel.newChat() }
      case .newChat: Task { await model.newChat() }
      case .search:
        hideArchived()
        if searchOpen { searchField.becomeFirstResponder() } else { toggleSearch() }
      case .settings: Task { await model.openSettings() }
      case .leaveArchived: hideArchived()
      case .closeSearch: toggleSearch()
      case .closeDrawer: closeDrawer?()
      case .history(let kind):
        hideArchived()
        hermes.history.choose(kind)
      case .destination(let name): Task { await model.openDestination(name) }
      }
    }

    /// Only the list showing scrolls to the top on a tap on the status bar:
    /// UIKit scrolls none while more than one on screen allows it.
    private func pickStatusBarList() {
      let list = SidebarHistory.statusBarList(showing: hermes.showing, archivedShown: archived != nil)
      collectionView.scrollsToTop = list == .chats
      hermes.panel.scrollsToTop = list == .hermes
      archived?.scrollsToTop = list == .archived
    }

    // MARK: Search

    private var searchOpen: Bool { !searchField.isHidden }

    /// The search button opens the field in the profile's place, as the
    /// sliding sidebar's does; open, it is Close, which brings the list back.
    private func toggleSearch() {
      if searchOpen {
        searchField.text = ""
        searchField.resignFirstResponder()
        searchField.isHidden = true
        profile.isHidden = false
        model.search("")
        hermes.model.search("")
      } else {
        searchField.isHidden = false
        profile.isHidden = true
        searchField.becomeFirstResponder()
      }
      restyleSearch()
      showConnection()
      UIAccessibility.post(notification: .layoutChanged, argument: searchOpen ? searchField : searchButton)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      textField.resignFirstResponder()
      return true
    }

    /// The field let the keys go: they come back to the shortcuts, unless
    /// something presented over the drawer has them.
    func textFieldDidEndEditing(_ textField: UITextField) {
      guard view.window != nil, presentedViewController == nil else { return }
      becomeFirstResponder()
    }

    /// Says what a search found when nothing on screen moves VoiceOver to it.
    private func announce(_ state: ChatListModel.SearchState, _ refusal: AlwaysRefusal?) {
      guard state == model.searchState, refusal == model.searchRefusal else { return }
      let said: String? =
        switch state {
        case .empty: model.strings.noResults
        case .failed: refusal?.words(model.strings) ?? model.strings.errorMessage
        default: nil
        }
      if let said { UIAccessibility.post(notification: .announcement, argument: said) }
    }

    // MARK: Row actions

    private func chatLine(at indexPath: IndexPath) -> ChatLine? {
      guard let id = dataSource.itemIdentifier(for: indexPath), case .chat(let line)? = model.row(id)
      else { return nil }
      return line
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
      if indexPaths.count == 1, let id = dataSource.itemIdentifier(for: indexPaths[0]),
        case .folder(let folder, _, _, _, _)? = model.row(id)
      {
        let actions = folderRowActions(folder, in: model.folders)
        guard !actions.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
          self?.menus.folderMenu(folder, actions)
        }
      }
      guard indexPaths.count == 1, let line = chatLine(at: indexPaths[0]), !line.actions.isEmpty
      else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        self?.menus.menu(line.chat, line.actions)
      }
    }

    /// The lift keeps to the row's highlight, so it stays inside the panel.
    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfiguration configuration: UIContextMenuConfiguration,
      highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
      ChatRowMenus.preview(of: collectionView.cellForItem(at: indexPath))
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfiguration configuration: UIContextMenuConfiguration,
      dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
      ChatRowMenus.preview(of: collectionView.cellForItem(at: indexPath))
    }

    #if DEBUG
      func collectionView(
        _ collectionView: UICollectionView,
        willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionAnimating?
      ) {
        drawer?.logKeys(menuShown: true)
      }

      func collectionView(
        _ collectionView: UICollectionView,
        willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionAnimating?
      ) {
        drawer?.logKeys(menuShown: false)
      }

      private var drawer: NativeDrawerController? {
        sequence(first: self as UIViewController, next: \.parent)
          .lazy.compactMap { $0 as? NativeDrawerController }.first
      }
    #endif

    // MARK: Archived chats

    /// Slides the archived chats in over the list, inside the panel, with
    /// a back button at the top.
    private func showArchived() {
      guard archived == nil, let panel = makeArchived?() else { return }
      archived = panel
      pickStatusBarList()
      panel.onBack = { [weak self] in self?.hideArchived() }
      addChild(panel)
      panel.view.frame = view.bounds
      panel.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(panel.view)
      panel.didMove(toParent: self)
      searchField.resignFirstResponder()
      slide(panel.view, in: true) { [weak self] in
        // Back before it had slid in: the list is VoiceOver's again.
        guard let self, self.archived === panel else { return }
        for subview in self.view.subviews where subview !== panel.view {
          subview.accessibilityElementsHidden = true
        }
        UIAccessibility.post(notification: .screenChanged, argument: panel.firstElement)
      }
    }

    private func hideArchived() {
      guard let panel = archived else { return }
      archived = nil
      panel.scrollsToTop = false
      pickStatusBarList()
      for subview in view.subviews where subview !== panel.view {
        subview.accessibilityElementsHidden = false
      }
      panel.willMove(toParent: nil)
      slide(panel.view, in: false) { [weak self] in
        panel.view.removeFromSuperview()
        panel.removeFromParent()
        // Opened again while this one slid out: the archived chats still
        // show, and the new panel has said so.
        guard let self, self.archived == nil else { return }
        self.archivedGone?()
        // VoiceOver lands back on the row that opened them.
        let row = self.dataSource.indexPath(for: "archived").flatMap {
          self.collectionView.cellForItem(at: $0)
        }
        UIAccessibility.post(notification: .screenChanged, argument: row)
      }
    }

    /// The panel's push: from the trailing edge, or a fade under Reduce
    /// Motion.
    private func slide(_ moving: UIView, in coming: Bool, done: @escaping () -> Void) {
      let away = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        ? -view.bounds.width : view.bounds.width
      let reduce = UIAccessibility.isReduceMotionEnabled
      let hidden = reduce ? CGAffineTransform.identity : CGAffineTransform(translationX: away, y: 0)
      if coming {
        moving.transform = hidden
        moving.alpha = reduce ? 0 : 1
      }
      UIView.animate(
        withDuration: reduce ? 0.2 : 0.35, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
        options: [.beginFromCurrentState, .allowUserInteraction]
      ) {
        moving.transform = coming ? .identity : hidden
        moving.alpha = coming || !reduce ? 1 : 0
      } completion: { _ in done() }
    }

    /// The floating chrome, laid out by hand as `_SlidingSidebarPage`
    /// positions it: the profile button on the bar under the status bar,
    /// New Chat on the bottom bar, the rows scrolling under both.
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let bounds = view.bounds
      let safe = view.safeAreaInsets
      let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      let top = safe.top + SidebarMetrics.bar
      let bottomGap = max(safe.bottom, SidebarMetrics.bottomGap)
      let bottom = bottomGap + SidebarMetrics.button
      topFade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top + SidebarMetrics.fade)
      bottomFade.frame = CGRect(
        x: 0, y: bounds.height - bottom - SidebarMetrics.fade, width: bounds.width,
        height: bottom + SidebarMetrics.fade)
      let size = SidebarMetrics.button
      let leading = SidebarMetrics.chromeInset
      let trailing = bounds.width - SidebarMetrics.chromeInset - size
      let barY = safe.top + (SidebarMetrics.bar - size) / 2
      profile.frame = CGRect(x: rightToLeft ? trailing : leading, y: barY, width: size, height: size)
      searchButton.frame = CGRect(
        x: rightToLeft ? leading : trailing, y: barY, width: size, height: size)
      let fieldWidth = bounds.width - 2 * SidebarMetrics.chromeInset - size - SidebarMetrics.gap
      searchField.frame = CGRect(
        x: rightToLeft ? leading + size + SidebarMetrics.gap : leading, y: barY + 4,
        width: max(fieldWidth, 0), height: size - 8)
      newChat.frame = CGRect(
        x: rightToLeft ? leading : trailing, y: bounds.height - bottomGap - size, width: size,
        height: size)
      // Between the profile and search buttons, as Flutter centres it.
      let pillWidth = connectionPill.width(
        fitting: bounds.width - 2 * (SidebarMetrics.chromeInset + size + SidebarMetrics.gap))
      connectionPill.frame = CGRect(
        x: (bounds.width - pillWidth) / 2, y: barY, width: pillWidth, height: size)
      hermes.switcher.frame = CGRect(
        x: rightToLeft ? bounds.width - leading - HistorySwitcher.width : leading,
        y: bounds.height - bottomGap - size, width: HistorySwitcher.width, height: size)
      syncBar.frame = CGRect(
        x: SidebarMetrics.chromeInset, y: top, width: bounds.width - 2 * SidebarMetrics.chromeInset,
        height: 3)
      // Room for the keyboard while it covers the list's end (search).
      let insets = UIEdgeInsets(top: top, left: 0, bottom: max(bottom, keyboardOverlap), right: 0)
      if collectionView.contentInset != insets {
        collectionView.contentInset = insets
        collectionView.verticalScrollIndicatorInsets = insets
      }
      hermes.panel.contentInsets = insets
    }

    /// The app's palette and language, now and as they change.
    private func restyle() {
      let strings = model.strings
      colors = ChatListColors(model.palette)
      view.backgroundColor = colors.background
      view.tintColor = colors.primary
      topFade.color = colors.background
      bottomFade.color = colors.background
      profile.accessibilityLabel = strings.account
      newChat.show(symbol: "square.and.pencil", tint: colors.foreground)
      newChat.accessibilityLabel = strings.newChat
      menus.strings = strings
      menus.colors = colors
      searchField.placeholder = strings.searchConversations
      searchField.textColor = colors.foreground
      restyleSearch()
      showProfile(model.profileImage)
      failedLabel.textColor = colors.secondary
      retry.setTitle(strings.retry, for: .normal)
      syncBar.progressTintColor = colors.primary
      syncBar.trackTintColor = colors.guide
      syncBar.accessibilityLabel = strings.sidebarSyncingChats
      hermes.restyle(strings: strings, colors: colors)
      showConnection()
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
      showContent()
    }

    private func restyleSearch() {
      searchButton.show(symbol: searchOpen ? "xmark" : "magnifyingglass", tint: colors.foreground)
      searchButton.accessibilityLabel =
        searchOpen ? model.strings.close : model.strings.searchConversations
    }

    /// Flutter's own profile button image, or its placeholder symbol while
    /// that loads (`buildSidebarProfileButton`).
    private func showProfile(_ image: Data?) {
      let picture = image.flatMap { UIImage(data: $0, scale: traitCollection.displayScale) }
      if let picture {
        profile.show(image: picture.withRenderingMode(.alwaysOriginal))
      } else {
        profile.show(symbol: "person.crop.circle.fill", tint: colors.foreground, size: 24)
      }
    }

    /// Timed as a view change too.
    private func showContent() {
      applied.begin()
      let content = hermesShowing ? .rows : model.content
      collectionView.isHidden = content != .rows || hermesShowing
      if content == .loading { status.startAnimating() } else { status.stopAnimating() }
      failedLabel.text = model.loadFailedWords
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

    /// The switcher picked a history, or Flutter reported another: the
    /// panel shows it, and a search open is closed, as the sliding sidebar
    /// closes its search on a switch. The archived chats are the chats': they
    /// go too (the chats themselves may have, with the last account).
    private func historyChanged() {
      let showing = hermesShowing
      guard hermes.panel.view.isHidden == showing else { return }
      tellOnScreen()  // First: closing the search reads again what failed on screen.
      if searchOpen { toggleSearch() }
      if showing { hideArchived() }
      hermes.panel.view.isHidden = !showing
      if showing {
        hermes.model.activate()
        connections.activate()
      }
      showConnection()
      showContent()
      pickStatusBarList()
      let first: Any? = showing ? hermes.panel.view : collectionView
      UIAccessibility.post(notification: .layoutChanged, argument: first)
    }

    /// The connection pill shows while the Hermes history does, there is
    /// another connection to switch to, and no search is open, as the
    /// sliding sidebar's bar has it.
    private func showConnection() {
      let shown = hermesShowing && connections.offered && !searchOpen
      connectionPill.isHidden = !shown
      guard shown else { return }
      connectionPill.show(connections, strings: model.strings, colors: colors)
      view.setNeedsLayout()
    }

    /// Says a switch did not happen; the pill already names the connection
    /// still in use.
    private func saySwitchFailed() {
      let done: () -> Void = { [weak connections] in connections?.switchFailed = false }
      guard view.window != nil, presentedViewController == nil else { return done() }
      let alert = UIAlertController(
        title: model.strings.hermesSwitchConnectionFailed, message: nil, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: model.strings.ok, style: .cancel) { _ in done() })
      present(alert, animated: true)
    }

    /// The sliding sidebar's bar under the top chrome while a sync runs,
    /// with its progress where the engine knows it.
    private func showSync(_ sync: SyncState?) {
      guard let sync, sync.running else {
        syncBar.isHidden = true
        return
      }
      syncBar.isHidden = false
      syncBar.setProgress(Float(sync.progress ?? 0.08), animated: false)
      syncBar.accessibilityValue = sync.progress.map {
        NumberFormatter.localizedString(from: NSNumber(value: $0), number: .percent)
      }
    }

    private func apply(_ sections: [ChatListSection]) {
      applied.begin()
      firstHeader = sections.first { $0.kind.collapsible }?.rows.first?.id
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
      // A row that refuses the highlight is never selected: a header takes
      // it (its cell hides the highlight) so that a tap opens or closes it.
      switch model.row(id) {
      case .empty?, .folderLoading?, .searchStatus?, nil: return false
      default: return true
      }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath)
      -> Bool
    {
      guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
      switch model.row(id) {
      case .empty?, .folderLoading?, .searchStatus?, nil: return false
      default: return true
      }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: false)
      guard let id = dataSource.itemIdentifier(for: indexPath), let row = model.row(id) else {
        return
      }
      let model = model
      switch row {
      case .chat(let line): Task { await model.open(chat: line.chat.id) }
      case .folder(let folder, _, _, _, _): Task { await model.openFolder(folder.id) }
      case .destination(let name, _): Task { await model.openDestination(name) }
      case .header(let kind, _): model.toggleSection(kind)
      case .archived: showArchived()
      case .folderLoading, .empty, .searchStatus: break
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

  /// The colours the rows and chrome draw with, from the theme tokens
  /// Flutter's sidebar reads (`theme_extensions.dart`).
  struct ChatListColors {
    /// `surfaceBackground`: the panel.
    let background: UIColor
    /// `textPrimary` (`neutralOnSurface`) and `textSecondary`.
    let foreground: UIColor
    let secondary: UIColor
    /// A section header's tone: the secondary one, moved 15 % toward the
    /// page in dark mode (`sidebarSectionHeaderColor`).
    let header: UIColor
    /// A badge's plate (`surfaceContainerHighest`: the card colour).
    let plate: UIColor
    let warning: UIColor
    let primary: UIColor
    let destructive: UIColor
    /// A selected row's fill and a pressed one's: a wash of the text colour
    /// (`sidebarRowHighlightColor`).
    let selected: UIColor
    let pressed: UIColor
    /// The tree's guide lines: the sidebar's text at 30 % on its background.
    let guide: UIColor

    init(_ palette: ConduitPalette) {
      let background = palette.uiColor(.background)
      let foreground = palette.uiColor(.neutralOnSurface)
      let secondary = palette.uiColor(.textSecondaryTone)
      self.background = background
      self.foreground = foreground
      self.secondary = secondary
      header = UIColor { traits in
        let tone = secondary.resolvedColor(with: traits)
        guard traits.userInterfaceStyle == .dark else { return tone }
        return NativeDrawerController.mix(tone, background.resolvedColor(with: traits), 0.15)
      }
      plate = palette.uiColor(.card)
      warning = palette.uiColor(.statusWarning60)
      primary = palette.uiColor(.primary)
      destructive = palette.uiColor(.destructive)
      func wash(light: CGFloat, dark: CGFloat) -> UIColor {
        UIColor { traits in
          foreground.resolvedColor(with: traits).withAlphaComponent(
            traits.userInterfaceStyle == .dark ? dark : light)
        }
      }
      selected = wash(light: 0.08, dark: 0.13)
      pressed = wash(light: 0.13, dark: 0.19)
      let sidebarText = palette.uiColor(.sidebarForeground)
      let sidebarBackground = palette.uiColor(.sidebarBackground)
      guide = UIColor { traits in
        NativeDrawerController.mix(
          sidebarBackground.resolvedColor(with: traits), sidebarText.resolvedColor(with: traits),
          0.30)
      }
    }
  }

  /// A row of the sliding sidebar, laid out as `ChatStyleSidebarTile` and
  /// the rows inside it are: a highlight inset by the gutter with 12 pt
  /// corners, content 24 pt in, the tree's guides in the gutter's column.
  final class SidebarRowCell: UICollectionViewListCell {
    private var row: ChatListRow?
    private var strings = ConduitStrings(languageTag: nil)
    private var colors: ChatListColors?
    private weak var model: ChatListModel?
    private weak var menus: ChatRowMenus?
    private var selectedRow = false

    private let highlight = UIView()
    private let guides = GuideView()
    private let line = UIStackView()
    private let glyph = UIImageView()
    private let dot = UIView()
    private let title = UILabel()
    /// A search hit's matching text, under its title.
    private let snippet = UILabel()
    private let texts = UIStackView()
    private let badge = BadgeLabel()
    /// The Archived row's count and chevron.
    private let count = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))
    private let pin = UIImageView(image: UIImage(systemName: "pin.fill"))
    private let hand = UIImageView(image: UIImage(systemName: "hand.raised.fill"))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let disclosure = UIButton(type: .system)
    /// A folder row's own element for VoiceOver, beside its disclosure
    /// button: activating it opens the folder page, as a tap does.
    private lazy var folderElement = ActivatingElement(accessibilityContainer: self)
    /// The Folders header's New Folder, laid over the header's trailing end
    /// as `SidebarSectionHeader` lays its trailing control, and the header's
    /// own element for VoiceOver beside it.
    private let newFolder = UIButton(configuration: .plain())
    private lazy var headerElement = ActivatingElement(accessibilityContainer: self)

    private var highlightLeading: NSLayoutConstraint!
    private var guidesWidth: NSLayoutConstraint!
    private var lineLeading: NSLayoutConstraint!
    private var lineTrailing: NSLayoutConstraint!
    private var lineTop: NSLayoutConstraint!
    private var lineBottom: NSLayoutConstraint!
    private var leastHeight: NSLayoutConstraint!
    private var centred: NSLayoutConstraint!
    private var titleLine: NSLayoutConstraint!
    private var glyphWidth: NSLayoutConstraint!

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundConfiguration = .clear()
      for view in [highlight, guides, line] {
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
      }
      highlight.layer.cornerRadius = SidebarMetrics.highlightRadius
      highlight.layer.cornerCurve = .continuous
      guides.isUserInteractionEnabled = false
      dot.layer.cornerRadius = SidebarMetrics.dot / 2
      glyph.contentMode = .center
      title.adjustsFontForContentSizeCategory = true
      title.lineBreakMode = .byTruncatingTail
      title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
      snippet.adjustsFontForContentSizeCategory = true
      snippet.numberOfLines = 2
      snippet.lineBreakMode = .byTruncatingTail
      texts.axis = .vertical
      texts.spacing = 2
      texts.addArrangedSubview(title)
      texts.addArrangedSubview(snippet)
      texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
      count.adjustsFontForContentSizeCategory = true
      chevron.contentMode = .center
      for mark in [pin, hand, spinner, count, chevron, disclosure] as [UIView] {
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        mark.setContentHuggingPriority(.required, for: .horizontal)
      }
      disclosure.addAction(
        UIAction { [weak self] _ in
          guard let self, case .folder(let folder, _, _, _, _)? = self.row else { return }
          self.model?.toggleFolder(folder.id)
        }, for: .primaryActionTriggered)
      newFolder.translatesAutoresizingMaskIntoConstraints = false
      newFolder.isHidden = true
      newFolder.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
      newFolder.setContentHuggingPriority(.defaultLow, for: .vertical)
      newFolder.addAction(
        UIAction { [weak self] _ in self?.menus?.promptNewFolder(in: nil) }, for: .primaryActionTriggered)
      contentView.addSubview(newFolder)
      NSLayoutConstraint.activate([
        contentView.trailingAnchor.constraint(
          equalTo: newFolder.trailingAnchor, constant: SidebarMetrics.contentInset),
        newFolder.widthAnchor.constraint(equalToConstant: SidebarMetrics.button),
        newFolder.topAnchor.constraint(equalTo: contentView.topAnchor),
        newFolder.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      ])
      line.axis = .horizontal
      line.alignment = .center
      line.spacing = SidebarMetrics.gap
      for view in [glyph, dot, texts, badge, pin, hand, spinner, count, chevron, disclosure] as [UIView] {
        line.addArrangedSubview(view)
      }
      let width: CGFloat = 0
      highlightLeading = highlight.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
      guidesWidth = guides.widthAnchor.constraint(equalToConstant: width)
      lineLeading = line.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
      lineTrailing = contentView.trailingAnchor.constraint(equalTo: line.trailingAnchor)
      lineTop = line.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor)
      lineBottom = contentView.bottomAnchor.constraint(greaterThanOrEqualTo: line.bottomAnchor)
      leastHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
      titleLine = title.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
      glyphWidth = glyph.widthAnchor.constraint(equalToConstant: 0)
      centred = line.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
      centred.priority = .defaultHigh
      NSLayoutConstraint.activate([
        highlightLeading,
        contentView.trailingAnchor.constraint(
          equalTo: highlight.trailingAnchor, constant: SidebarMetrics.gutter),
        highlight.topAnchor.constraint(equalTo: contentView.topAnchor, constant: SidebarMetrics.rowGap),
        contentView.bottomAnchor.constraint(
          equalTo: highlight.bottomAnchor, constant: SidebarMetrics.rowGap),
        guides.leadingAnchor.constraint(
          equalTo: contentView.leadingAnchor, constant: SidebarMetrics.gutter),
        guides.topAnchor.constraint(equalTo: contentView.topAnchor),
        guides.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        guidesWidth, lineLeading, lineTrailing, lineTop, lineBottom, leastHeight, titleLine, centred,
      ])
      // Below required, so the stack view can fold a hidden part to nothing.
      let sizes = [
        glyphWidth!,
        dot.widthAnchor.constraint(equalToConstant: SidebarMetrics.dot),
        dot.heightAnchor.constraint(equalToConstant: SidebarMetrics.dot),
        disclosure.widthAnchor.constraint(equalToConstant: SidebarMetrics.button),
        disclosure.heightAnchor.constraint(equalToConstant: SidebarMetrics.button),
      ]
      for size in sizes { size.priority = .init(999) }
      NSLayoutConstraint.activate(sizes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The row's own height: the sidebar's 46 pt rows and 44 pt headers,
    /// under the least height a list cell otherwise keeps.
    override func preferredLayoutAttributesFitting(
      _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
      let attributes = super.preferredLayoutAttributesFitting(layoutAttributes)
      let fitted = contentView.systemLayoutSizeFitting(
        CGSize(width: layoutAttributes.size.width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel)
      attributes.size.height = fitted.height.rounded(.up)
      return attributes
    }

    func show(
      _ row: ChatListRow, first: Bool, strings: ConduitStrings, colors: ChatListColors,
      model: ChatListModel?, menus: ChatRowMenus?
    ) {
      let previous = self.row
      self.row = row
      self.strings = strings
      self.colors = colors
      self.model = model
      self.menus = menus
      configure(first: first, turning: previous)
    }

    /// A chat's menu, for VoiceOver: built when it asks, not per row drawn.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get {
        guard case .chat(let line)? = row, let menus, !line.actions.isEmpty else { return nil }
        return menus.accessibilityActions(line.chat, line.actions)
      }
      set {}
    }

    override var isHighlighted: Bool {
      didSet { paintHighlight() }
    }

    /// The panel's own colour under the row: the lifted row is drawn on it,
    /// so the rows beneath do not show through.
    var liftBackground: UIColor { colors?.background ?? .systemBackground }

    /// The highlight's rounded rectangle, in the cell's own points.
    var highlightPath: UIBezierPath {
      layoutIfNeeded()
      return UIBezierPath(
        roundedRect: highlight.convert(highlight.bounds, to: self),
        cornerRadius: SidebarMetrics.highlightRadius)
    }

    private func paintHighlight() {
      guard let colors else { return }
      highlight.backgroundColor =
        isHighlighted ? colors.pressed : selectedRow ? colors.selected : .clear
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
      if !newFolder.isHidden {
        let button = newFolder.convert(newFolder.bounds, to: self)
        var frame = bounds
        if effectiveUserInterfaceLayoutDirection == .rightToLeft {
          frame.origin.x = button.maxX
          frame.size.width = bounds.width - button.maxX
        } else {
          frame.size.width = button.minX
        }
        headerElement.accessibilityFrameInContainerSpace = frame
      }
    }

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight, _ style: UIFont.TextStyle)
      -> UIFont
    {
      UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    // swiftlint:disable:next function_body_length
    private func configure(first: Bool, turning previous: ChatListRow?) {
      guard let row, let colors else { return }
      // Reset to a plain row with nothing but the title.
      for view in [glyph, dot, snippet, badge, pin, hand, spinner, count, chevron, disclosure, newFolder]
        as [UIView]
      {
        view.isHidden = true
      }
      spinner.stopAnimating()
      title.isHidden = false
      texts.isHidden = false
      title.textAlignment = .natural
      title.numberOfLines = 1
      title.textColor = colors.foreground
      title.font = Self.font(SidebarMetrics.titleSize, .regular, .body)
      line.setCustomSpacing(SidebarMetrics.gap, after: glyph)
      line.setCustomSpacing(SidebarMetrics.gap, after: dot)
      glyph.transform = .identity
      var tree: TreeGuides?
      var leading = SidebarMetrics.contentInset
      var trailing = SidebarMetrics.contentInset
      var least = SidebarMetrics.rowHeight + 2 * SidebarMetrics.rowGap
      var padding = SidebarMetrics.rowGap + SidebarMetrics.gap
      selectedRow = false
      highlight.isHidden = false
      badge.colors = colors
      isAccessibilityElement = true
      accessibilityElements = nil
      accessibilityLabel = nil
      accessibilityTraits = .button
      accessibilityValue = nil
      Self.setExpanded(nil, on: self)

      switch row {
      case .chat(let chatLine):
        let chat = chatLine.chat
        tree = chatLine.guides
        selectedRow = chatLine.selected
        title.text = chat.title.isEmpty ? strings.untitled : chat.title
        if chatLine.unread {
          title.font = Self.font(SidebarMetrics.titleSize, .semibold, .body)
          dot.isHidden = false
          dot.backgroundColor = colors.foreground
        }
        if chat.onDevice {
          badge.text = strings.onDevice
          badge.isHidden = false
        }
        if chatLine.showsPin {
          pin.isHidden = false
          pin.tintColor = colors.secondary
          pin.preferredSymbolConfiguration = .init(pointSize: 12, weight: .regular)
        }
        if chat.awaitingApproval, !chatLine.opening {
          hand.isHidden = false
          hand.tintColor = colors.warning
          hand.preferredSymbolConfiguration = .init(pointSize: 14, weight: .regular)
        } else if chat.answering || chatLine.opening {
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
        }
        if let found = chatLine.snippet {
          snippet.isHidden = false
          let font = Self.font(15, .regular, .subheadline)
          let text = NSMutableAttributedString(
            string: found.text, attributes: [.font: font, .foregroundColor: colors.secondary])
          let bold = Self.font(15, .semibold, .subheadline)
          for match in found.matches {
            text.addAttributes([.font: bold, .foregroundColor: colors.foreground], range: match)
          }
          snippet.attributedText = text
        }
        accessibilityLabel = spoken(chatLine)
        if let found = chatLine.snippet { accessibilityLabel? += ", \(found.text)" }
        if selectedRow { accessibilityTraits.insert(.selected) }

      case .folder(let folder, _, let open, let isShown, let folderGuides):
        tree = folderGuides
        selectedRow = isShown
        least = SidebarMetrics.folderRowHeight + 2 * SidebarMetrics.rowGap
        padding = SidebarMetrics.rowGap + 2
        title.text = folder.name
        title.textColor = isShown ? colors.foreground : colors.secondary
        title.font = Self.font(SidebarMetrics.titleSize, isShown ? .semibold : .regular, .body)
        glyph.isHidden = false
        glyph.image = Self.folderImage(folder.icon)
        glyph.tintColor = isShown ? colors.foreground : colors.secondary
        glyph.preferredSymbolConfiguration = .init(pointSize: SidebarMetrics.folderSymbol)
        glyphWidth.constant = UIFontMetrics(forTextStyle: .body).scaledValue(
          for: SidebarMetrics.folderSymbol)
        line.setCustomSpacing(SidebarMetrics.folderGap, after: glyph)
        if folder.shared {
          badge.text = strings.sharedBadge
          badge.isHidden = false
        }
        // The disclosure button's 44 pt box ends where a row's content does,
        // as the compact icon button does in Flutter's folder row.
        disclosure.isHidden = false
        disclosure.setImage(UIImage(systemName: open ? "chevron.down" : "chevron.forward"), for: .normal)
        disclosure.setPreferredSymbolConfiguration(
          .init(pointSize: SidebarMetrics.disclosureSymbol, weight: .light), forImageIn: .normal)
        disclosure.tintColor = colors.secondary
        disclosure.accessibilityLabel = folder.name
        Self.setExpanded(open, on: disclosure, strings: strings)
        folderElement.accessibilityLabel =
          folder.shared ? "\(folder.name), \(strings.sharedBadge)" : folder.name
        folderElement.accessibilityTraits = isShown ? [.button, .selected] : .button
        folderElement.onActivate = { [weak self] in
          guard let model = self?.model else { return }
          Task { await model.openFolder(folder.id) }
        }
        // Its menu, read when VoiceOver asks: Move depends on the others.
        folderElement.actions = { [weak self] in
          guard let model = self?.model, let menus = self?.menus else { return nil }
          let actions = folderRowActions(folder, in: model.folders)
          return actions.isEmpty ? nil : menus.folderAccessibilityActions(folder, actions)
        }
        isAccessibilityElement = false
        accessibilityElements = [folderElement, disclosure]

      case .folderLoading(_, let depth):
        leading += CGFloat(depth) * CGFloat(TreeGuides.segmentWidth) + CGFloat(TreeGuides.segmentWidth)
        title.isHidden = true
        texts.isHidden = true
        spinner.isHidden = false
        spinner.color = colors.primary
        spinner.startAnimating()
        highlight.isHidden = true
        // The spinner says it is in progress.
        isAccessibilityElement = false

      case .destination(let name, let isShown):
        selectedRow = isShown
        title.text = Self.destinationLabel(name, strings)
        glyph.isHidden = false
        glyph.image = UIImage(systemName: Self.destinationSymbol(name))
        glyph.tintColor = colors.foreground
        glyph.preferredSymbolConfiguration = .init(
          pointSize: UIFontMetrics(forTextStyle: .body).scaledValue(
            for: SidebarMetrics.destinationSymbol))
        glyphWidth.constant = UIFontMetrics(forTextStyle: .body).scaledValue(
          for: SidebarMetrics.destinationColumn)
        line.setCustomSpacing(SidebarMetrics.destinationGap, after: glyph)
        accessibilityLabel = title.text
        if isShown { accessibilityTraits.insert(.selected) }

      case .header(let kind, let open):
        highlight.isHidden = true
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset
        least = 0
        padding = 0
        lineTop.constant = first ? SidebarMetrics.firstHeaderTop : SidebarMetrics.headerTop
        title.text = sectionTitle(kind)
        title.textColor = colors.header
        title.font = Self.font(SidebarMetrics.headerSize, .semibold, .subheadline)
        // The chevron before the title, pointing down while open and toward
        // the trailing edge while closed, turning as it changes. With
        // nothing to close, its column stays, empty.
        glyph.isHidden = false
        glyph.image = open == nil ? nil : UIImage(systemName: "chevron.down")
        glyph.tintColor = colors.header
        glyph.preferredSymbolConfiguration = .init(font: title.font, scale: .small)
        glyphWidth.constant = UIFontMetrics(forTextStyle: .subheadline).scaledValue(
          for: SidebarMetrics.headerChevronColumn)
        line.setCustomSpacing(SidebarMetrics.headerChevronGap, after: glyph)
        let closed = CGAffineTransform(
          rotationAngle: effectiveUserInterfaceLayoutDirection == .rightToLeft ? .pi / 2 : -.pi / 2)
        let turned: CGAffineTransform = open == false ? closed : .identity
        if case .header(let wasKind, let wasOpen?)? = previous, let open, wasKind == kind, wasOpen != open,
          !UIAccessibility.isReduceMotionEnabled
        {
          glyph.transform = open ? closed : .identity
          UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) {
            self.glyph.transform = turned
          }
        } else {
          glyph.transform = turned
        }
        accessibilityLabel = title.text
        accessibilityTraits = open == nil ? .header : [.header, .button]
        Self.setExpanded(open, on: self, strings: strings)
        if kind == .folders {
          trailing = SidebarMetrics.gap + SidebarMetrics.button + SidebarMetrics.contentInset
          showNewFolder(open: open, colors: colors)
        }

      case .archived(let total):
        title.text = strings.archived
        glyph.isHidden = false
        glyph.image = UIImage(systemName: "archivebox")
        glyph.tintColor = colors.foreground
        glyph.preferredSymbolConfiguration = .init(
          pointSize: UIFontMetrics(forTextStyle: .body).scaledValue(for: SidebarMetrics.folderSymbol))
        glyphWidth.constant = UIFontMetrics(forTextStyle: .body).scaledValue(
          for: SidebarMetrics.destinationColumn)
        line.setCustomSpacing(SidebarMetrics.gap, after: glyph)
        count.isHidden = false
        count.text = NumberFormatter.localizedString(from: NSNumber(value: total), number: .decimal)
        count.font = Self.font(15, .regular, .subheadline)
        count.textColor = colors.secondary
        chevron.isHidden = false
        chevron.tintColor = colors.secondary
        chevron.preferredSymbolConfiguration = .init(
          pointSize: SidebarMetrics.disclosureSymbol, weight: .semibold)
        accessibilityLabel = "\(strings.archived), \(count.text ?? "")"

      case .searchStatus(let state, _):
        highlight.isHidden = true
        padding = 16
        if state == .searching {
          texts.isHidden = true
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
          isAccessibilityElement = false
        } else {
          title.text = state == .failed ? model?.searchFailedWords ?? strings.errorMessage : strings.noResults
          title.textColor = colors.secondary
          title.textAlignment = .center
          title.numberOfLines = 0
          accessibilityLabel = title.text
          accessibilityTraits = .staticText
        }

      case .empty:
        highlight.isHidden = true
        title.text = strings.noConversationsYet
        title.textColor = colors.secondary
        title.textAlignment = .center
        title.numberOfLines = 0
        padding = 16
        accessibilityLabel = title.text
        accessibilityTraits = .staticText
      }

      let guideWidth = CGFloat(tree?.width ?? 0)
      guides.show(tree, color: colors.guide)
      guidesWidth.constant = guideWidth
      highlightLeading.constant = SidebarMetrics.gutter + guideWidth
      lineLeading.constant = leading + guideWidth
      lineTrailing.constant = trailing
      if case .header = row {} else { lineTop.constant = padding }
      lineBottom.constant = (row.isHeader ? SidebarMetrics.headerBottom : padding)
      titleLine.constant =
        row.isHeader
        ? UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: SidebarMetrics.headerLine) : 0
      leastHeight.constant = least
      // A header sits 20 pt under what is above it and 4 pt over its rows;
      // centring it would make the cell grow until both gaps were the larger.
      centred.isActive = !row.isHeader
      paintHighlight()
      // The row speaks for itself; its symbols, badges and spinner are
      // drawn for the eye only.
      line.accessibilityElementsHidden = isAccessibilityElement
    }

    /// New Folder at the Folders header's trailing end, drawn on the
    /// title's line: half the difference between the space above the
    /// title and below it. The header is then two elements for VoiceOver.
    private func showNewFolder(open: Bool?, colors: ChatListColors) {
      newFolder.isHidden = false
      var button = UIButton.Configuration.plain()
      button.image = UIImage(systemName: "folder.badge.plus")
      button.preferredSymbolConfigurationForImage = .init(pointSize: SidebarMetrics.newFolderSymbol)
      button.baseForegroundColor = colors.secondary
      button.contentInsets = NSDirectionalEdgeInsets(
        top: lineTop.constant - SidebarMetrics.headerBottom, leading: 0, bottom: 0, trailing: 0)
      newFolder.configuration = button
      newFolder.accessibilityLabel = strings.newFolder
      headerElement.accessibilityLabel = title.text
      headerElement.accessibilityTraits = accessibilityTraits
      headerElement.accessibilityValue = nil
      Self.setExpanded(open, on: headerElement, strings: strings)
      headerElement.onActivate =
        open == nil
        ? nil
        : { [weak self] in
          guard let self, case .header(let kind, _)? = self.row else { return }
          self.model?.toggleSection(kind)
        }
      isAccessibilityElement = false
      accessibilityElements = [headerElement, newFolder]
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

    static func destinationLabel(_ name: String, _ strings: ConduitStrings) -> String {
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
    private static func setExpanded(_ open: Bool?, on view: NSObject, strings: ConduitStrings? = nil) {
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
    private static func folderImage(_ icon: String?) -> UIImage? {
      guard let icon, !icon.isEmpty else { return UIImage(systemName: "folder") }
      if let made = emoji[icon] { return made }
      let font = UIFont.systemFont(ofSize: SidebarMetrics.folderSymbol)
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

  extension ChatListRow {
    fileprivate var isHeader: Bool {
      if case .header = self { return true }
      return false
    }
  }

  /// The tree's guide lines beside a row (`FolderTreeHierarchyNode`).
  private final class GuideView: UIView {
    private let lines = CAShapeLayer()
    private var guides: TreeGuides?

    override init(frame: CGRect) {
      super.init(frame: frame)
      lines.fillColor = nil
      lines.lineWidth = CGFloat(TreeGuides.strokeWidth)
      layer.addSublayer(lines)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ guides: TreeGuides?, color: UIColor) {
      self.guides = guides
      isHidden = guides == nil
      lines.strokeColor = color.resolvedColor(with: traitCollection).cgColor
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      lines.frame = bounds
      guard let guides else { return }
      let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let path = UIBezierPath()
      for line in guides.lines(height: Double(bounds.height)) {
        let x1 = rightToLeft ? bounds.width - CGFloat(line.x1) : CGFloat(line.x1)
        let x2 = rightToLeft ? bounds.width - CGFloat(line.x2) : CGFloat(line.x2)
        path.move(to: CGPoint(x: x1, y: CGFloat(line.y1)))
        path.addLine(to: CGPoint(x: x2, y: CGFloat(line.y2)))
      }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      lines.path = path.cgPath
      CATransaction.commit()
    }
  }

  /// The fade under the floating chrome (`ConduitChromeGradientFade`): the
  /// panel's colour at 92, 72, 28 and 0 % at 0, 30, 65 and 100 % of its
  /// height, from the edge inward.
  final class FadeView: UIView {
    enum Edge { case top, bottom }

    private let edge: Edge
    var color: UIColor = .systemBackground {
      didSet { paint() }
    }

    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(edge: Edge) {
      self.edge = edge
      super.init(frame: .zero)
      isUserInteractionEnabled = false
      accessibilityElementsHidden = true
      paint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      paint()
    }

    private func paint() {
      guard let gradient = layer as? CAGradientLayer else { return }
      let base = color.resolvedColor(with: traitCollection)
      var alphas: [CGFloat] = [0.92, 0.72, 0.28, 0]
      if edge == .bottom { alphas.reverse() }
      gradient.colors = alphas.map { base.withAlphaComponent($0).cgColor }
      gradient.locations = [0, 0.3, 0.65, 1]
    }
  }

  /// A 44 pt round chrome button: glass from iOS 26, as Flutter's native
  /// glass buttons are, and a plain grey disc before.
  final class RoundButton: UIButton {
    init() {
      super.init(frame: .zero)
      var configuration: UIButton.Configuration
      if #available(iOS 26, *) {
        configuration = .glass()
      } else {
        configuration = .gray()
      }
      configuration.cornerStyle = .capsule
      configuration.contentInsets = .zero
      self.configuration = configuration
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(symbol: String, tint: UIColor, size: CGFloat = 20) {
      configuration?.image = UIImage(
        systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size))
      configuration?.baseForegroundColor = tint
    }

    /// The image is the whole button's canvas, centred at its own size.
    func show(image: UIImage) {
      configuration?.image = image
    }
  }

  /// A small label on a tinted plate: "On device", "Shared", as the Flutter
  /// sidebar's badges (10 pt semibold, 4 by 2 pt padding, 4 pt corners).
  /// Read as part of its row, not on its own. At most 104 pt wide, its text
  /// cut short beyond, as the Flutter tile's "On device": at the largest
  /// text sizes the title keeps the rest of the row.
  private final class BadgeLabel: UILabel {
    var colors: ChatListColors? {
      didSet {
        textColor = colors?.secondary
        backgroundColor = colors?.plate
      }
    }

    private static let insets = UIEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)

    override init(frame: CGRect) {
      super.init(frame: frame)
      font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
        for: .systemFont(ofSize: 10, weight: .semibold))
      adjustsFontForContentSizeCategory = true
      lineBreakMode = .byTruncatingTail
      layer.cornerRadius = 4
      layer.masksToBounds = true
      isAccessibilityElement = false
      // Below required, so the width's limit can cut it short; above the
      // title, which gives way first.
      setContentCompressionResistancePriority(.init(999), for: .horizontal)
      setContentHuggingPriority(.required, for: .horizontal)
      widthAnchor.constraint(lessThanOrEqualToConstant: 104).isActive = true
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

  /// An element VoiceOver activates by calling `onActivate`.
  final class ActivatingElement: UIAccessibilityElement {
    var onActivate: (() -> Void)?
    /// Its custom actions, made when VoiceOver asks for them.
    var actions: (() -> [UIAccessibilityCustomAction]?)?

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get { actions?() }
      set {}
    }

    override func accessibilityActivate() -> Bool {
      onActivate?()
      return onActivate != nil
    }
  }
#endif
