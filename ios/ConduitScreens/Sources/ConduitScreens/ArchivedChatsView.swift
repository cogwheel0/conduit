#if os(iOS)
  import Combine
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import UIKit

  /// The archived chats as a native screen, pushed over the app.
  @MainActor
  public enum ArchivedChatsScreen {
    /// The screen, talking to the host through `client` (nil: there is no
    /// client, and it says it cannot reach the app). What it hands back
    /// goes to `handBack`, and the screen goes after it.
    public static func make(
      client: ScreenHostClient?,
      handBack: @escaping (ArchivedChatsModel.Exit) -> Void
    ) -> UIViewController {
      let model = ArchivedChatsModel(client: client)
      let controller = ArchivedListViewController(model: model, chrome: .screen, shownChat: nil)
      controller.navigationItem.title = model.strings.archived
      controller.navigationItem.largeTitleDisplayMode = .never
      model.onExit = handBack
      return controller
    }
  }

  /// The archived chats in the chat list's own rows, with its menus: on the
  /// full screen above, with swipes too, or in the native drawer's panel,
  /// where the chat list's Archived row slides it in and the drawer's own
  /// sideways drag leaves no room for swipes.
  final class ArchivedListViewController: UIViewController, UICollectionViewDelegate {
    enum Chrome {
      /// Pushed on the screen's navigation bar.
      case screen
      /// Inside the drawer's panel: a round back button and the title over
      /// a fade, as the sliding sidebar's chrome.
      case panel
    }

    /// The panel's back button was pressed.
    var onBack: (() -> Void)?

    /// Whether a tap on the status bar scrolls the rows to the top.
    var scrollsToTop = true {
      didSet { if isViewLoaded { collectionView.scrollsToTop = scrollsToTop } }
    }

    private let model: ArchivedChatsModel
    private let chrome: Chrome
    private let shownChat: String?
    private var watching: Set<AnyCancellable> = []
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var collectionView: UICollectionView!
    private var colors: ChatListColors
    private lazy var menus = ChatRowMenus(target: model, presenter: self)
    private var rows: [String: ChatListRow] = [:]
    private let back = RoundButton()
    private let titleLabel = UILabel()
    private let topFade = FadeView(edge: .top)
    private let status = UIActivityIndicatorView(style: .medium)
    private let notice = UIStackView()
    private let noticeImage = UIImageView(image: UIImage(systemName: "archivebox"))
    private let noticeLabel = UILabel()
    private let retry = UIButton(configuration: .bordered())

    /// The id of the row that pages in more while a page is on its way.
    private static let more = "more"

    init(model: ArchivedChatsModel, chrome: Chrome, shownChat: String?) {
      self.model = model
      self.chrome = chrome
      self.shownChat = shownChat
      colors = ChatListColors(model.palette)
      super.init(nibName: nil, bundle: nil)
      model.onAppearance = { [weak self] appearance in
        let style = appearance.style.interfaceStyle
        self?.overrideUserInterfaceStyle = style
        self?.navigationController?.overrideUserInterfaceStyle = style
        if let self { self.navigationItem.title = self.model.strings.archived }
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Where VoiceOver starts: the back button in the panel.
    var firstElement: Any? { chrome == .panel ? back : collectionView }

    override func viewDidLoad() {
      super.viewDidLoad()
      var list = UICollectionLayoutListConfiguration(appearance: .plain)
      list.showsSeparators = false
      list.backgroundColor = .clear
      if chrome == .screen {
        list.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
          self?.swipes(at: indexPath, leading: true)
        }
        list.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
          self?.swipes(at: indexPath, leading: false)
        }
      }
      collectionView = UICollectionView(
        frame: view.bounds, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: list))
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.delegate = self
      collectionView.scrollsToTop = scrollsToTop
      // A list shorter than the view still pulls to refresh.
      collectionView.alwaysBounceVertical = true
      if chrome == .panel { collectionView.contentInsetAdjustmentBehavior = .never }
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

      let cell = UICollectionView.CellRegistration<SidebarRowCell, String> { [weak self] cell, _, id in
        guard let self, let row = self.rows[id] else { return }
        cell.show(
          row, first: false, strings: self.model.strings, colors: self.colors, model: nil,
          menus: self.menus)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }

      status.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(status)
      noticeImage.preferredSymbolConfiguration = .init(textStyle: .largeTitle)
      noticeImage.isAccessibilityElement = false
      noticeLabel.numberOfLines = 0
      noticeLabel.textAlignment = .center
      noticeLabel.font = .preferredFont(forTextStyle: .body)
      noticeLabel.adjustsFontForContentSizeCategory = true
      retry.addAction(
        UIAction { [weak model] _ in
          guard let model else { return }
          Task { await model.retry() }
        }, for: .primaryActionTriggered)
      notice.axis = .vertical
      notice.spacing = 12
      notice.alignment = .center
      for part in [noticeImage, noticeLabel, retry] { notice.addArrangedSubview(part) }
      notice.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(notice)
      NSLayoutConstraint.activate([
        status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        status.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        notice.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        notice.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        notice.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      ])

      if chrome == .panel {
        view.addSubview(topFade)
        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(
          for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.maximumContentSizeCategory = .accessibilityMedium
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header
        view.addSubview(titleLabel)
        back.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .primaryActionTriggered)
        view.addSubview(back)
      }

      model.$chats.combineLatest(model.$loadingMore, model.$hermesOnly)
        .sink { [weak self] chats, loadingMore, _ in self?.apply(chats ?? [], loadingMore: loadingMore) }
        .store(in: &watching)
      model.$palette.combineLatest(model.$strings)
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
      restyle()
    }

    /// The panel's chrome, laid out as the chat list's: the back button on
    /// the bar under the status bar, the title centred on it.
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      guard chrome == .panel else { return }
      let bounds = view.bounds
      let safe = view.safeAreaInsets
      let size = SidebarMetrics.button
      let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      let top = safe.top + SidebarMetrics.bar
      topFade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top + SidebarMetrics.fade)
      let y = safe.top + (SidebarMetrics.bar - size) / 2
      back.frame = CGRect(
        x: rightToLeft ? bounds.width - SidebarMetrics.chromeInset - size : SidebarMetrics.chromeInset,
        y: y, width: size, height: size)
      let inset = SidebarMetrics.chromeInset + size + SidebarMetrics.gap
      titleLabel.frame = CGRect(x: inset, y: y, width: max(bounds.width - 2 * inset, 0), height: size)
      let insets = UIEdgeInsets(
        top: top, left: 0, bottom: max(safe.bottom, SidebarMetrics.bottomGap), right: 0)
      if collectionView.contentInset != insets {
        collectionView.contentInset = insets
        collectionView.verticalScrollIndicatorInsets = insets
      }
    }

    private func restyle() {
      let strings = model.strings
      colors = ChatListColors(model.palette)
      menus.strings = strings
      menus.colors = colors
      view.backgroundColor = colors.background
      view.tintColor = colors.primary
      topFade.color = colors.background
      titleLabel.text = strings.archived
      titleLabel.textColor = colors.foreground
      back.show(symbol: "chevron.backward", tint: colors.foreground)
      back.accessibilityLabel = strings.back
      retry.setTitle(strings.retry, for: .normal)
      noticeImage.tintColor = colors.secondary
      noticeLabel.textColor = colors.secondary
      view.semanticContentAttribute = strings.rightToLeft ? .forceRightToLeft : .forceLeftToRight
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
      showContent()
    }

    private func showContent() {
      let content = model.content
      if content == .loading { status.startAnimating() } else { status.stopAnimating() }
      let strings = model.strings
      switch content {
      case .failed, .unreachable(canRetry: true):
        collectionView.isHidden = true
        notice.isHidden = false
        noticeImage.isHidden = true
        let refusal = content == .unreachable(canRetry: true) ? nil : model.loadRefusal
        noticeLabel.text = refusal?.words(strings) ?? strings.failedToLoadChats
        retry.isHidden = false
        notice.isUserInteractionEnabled = true
      case .unreachable(canRetry: false):
        collectionView.isHidden = true
        notice.isHidden = false
        noticeImage.isHidden = true
        noticeLabel.text = strings.failedToLoadChats
        retry.isHidden = true
      case .empty:
        // Pull to refresh still works on the empty list.
        collectionView.isHidden = false
        notice.isHidden = false
        noticeImage.isHidden = false
        noticeLabel.text = strings.archivedChatsEmpty
        retry.isHidden = true
        notice.isUserInteractionEnabled = false
      case .loading:
        collectionView.isHidden = true
        notice.isHidden = true
      case .rows:
        collectionView.isHidden = false
        notice.isHidden = true
      }
    }

    /// The rows, as the chat list draws a chat: only those whose content
    /// changed are drawn again.
    private func apply(_ chats: [ChatSummary], loadingMore: Bool) {
      var next: [String: ChatListRow] = [:]
      var order: [String] = []
      for chat in chats {
        let row = ChatListRow.chat(
          ChatLine(
            chat: chat, depth: 0, selected: chat.id == shownChat, opening: false, showsPin: false,
            folderId: nil))
        guard next[row.id] == nil else { continue }
        next[row.id] = row
        order.append(row.id)
      }
      if loadingMore {
        next[Self.more] = .searchStatus(.searching)
        order.append(Self.more)
      }
      let changed = order.filter { id in rows[id].map { $0 != next[id] } ?? false }
      rows = next
      var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
      snapshot.appendSections([0])
      snapshot.appendItems(order)
      if !changed.isEmpty { snapshot.reconfigureItems(changed) }
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func chatLine(at indexPath: IndexPath) -> ChatLine? {
      guard let id = dataSource.itemIdentifier(for: indexPath), case .chat(let line)? = rows[id]
      else { return nil }
      return line
    }

    private func swipes(at indexPath: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
      guard let line = chatLine(at: indexPath) else { return nil }
      return menus.swipes(line.chat, line.actions, leading: leading)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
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

    // A row refusing the highlight is never selected, so both say the same:
    // a chat that cannot open (Hermes only) and the paging row take neither.
    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath)
      -> Bool
    { model.canOpen && chatLine(at: indexPath) != nil }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath)
      -> Bool
    { model.canOpen && chatLine(at: indexPath) != nil }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: false)
      guard let line = chatLine(at: indexPath) else { return }
      model.open(line.chat.id)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      guard let line = chatLine(at: indexPath) else { return }
      let model = model
      Task { await model.rowAppeared(line.chat.id) }
    }
  }
#endif
