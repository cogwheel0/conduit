#if os(iOS)
  import Combine
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import UIKit

  /// The Hermes history's part of the chat list's screen: its panel, laid
  /// over the chat rows and under the floating chrome, the switcher at the
  /// bottom left, and which history shows.
  @MainActor
  final class HermesHistoryPart {
    let history: SidebarHistory
    let model: HermesSessionsModel
    let panel: HermesSessionsViewController
    let switcher: HistorySwitcher
    /// The history shown, as the switcher last said: `history.selected` is
    /// still the old one while its change is told.
    private(set) var showing = SidebarHistory.Kind.chats
    private var watching: Set<AnyCancellable> = []

    init(
      history: SidebarHistory, model: HermesSessionsModel,
      icons: (chats: UIImage?, hermes: UIImage?)
    ) {
      self.history = history
      self.model = model
      panel = HermesSessionsViewController(model: model, colors: ChatListColors(.named(nil)))
      switcher = HistorySwitcher(chatsIcon: icons.chats, hermesIcon: icons.hermes)
      switcher.onChoose = { [weak history] kind in history?.choose(kind) }
    }

    /// Puts the panel in `parent`'s view just above `rows`, hidden until the
    /// Hermes history shows; `changed` is called now and each time the
    /// history shown changes.
    func attach(to parent: UIViewController, above rows: UIView, changed: @escaping () -> Void) {
      parent.addChild(panel)
      panel.view.frame = parent.view.bounds
      panel.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      panel.view.isHidden = true
      parent.view.insertSubview(panel.view, aboveSubview: rows)
      panel.didMove(toParent: parent)
      history.$selected
        .combineLatest(history.$offered)
        .sink { [weak self] selected, offered in
          guard let self else { return }
          self.switcher.isHidden = !offered
          self.switcher.show(selected)
          self.showing = selected
          changed()
        }
        .store(in: &watching)
    }

    func restyle(strings: ConduitStrings, colors: ChatListColors) {
      panel.strings = strings
      panel.colors = colors
      switcher.restyle(strings: strings, colors: colors)
    }
  }

  /// The Hermes history in the native drawer's panel, under the chat list's
  /// floating chrome, which `ChatListViewController` keeps: the rows as the
  /// chat list draws its own (`SidebarMetrics`), from `HermesSessionsModel`.
  /// No swipes: the drawer's sideways drag owns them, and every action is in
  /// the menu.
  final class HermesSessionsViewController: UIViewController, UICollectionViewDelegate {
    let model: HermesSessionsModel
    private var watching: Set<AnyCancellable> = []
    private var dataSource: UICollectionViewDiffableDataSource<HermesListSection.Kind, String>!
    private var collectionView: UICollectionView!
    private lazy var menus = HermesRowMenus(target: model, presenter: self)
    private let status = UIActivityIndicatorView(style: .medium)
    private let failed = UIStackView()
    private let failedLabel = UILabel()
    private let retry = UIButton(configuration: .bordered())
    private var firstHeader: String?

    var strings = ConduitStrings(languageTag: nil) {
      didSet { restyle() }
    }
    var colors: ChatListColors {
      didSet { restyle() }
    }

    /// Whether a tap on the status bar scrolls the rows to the top.
    var scrollsToTop = true {
      didSet { if isViewLoaded { collectionView.scrollsToTop = scrollsToTop } }
    }

    /// Room for the floating chrome and the keyboard, set by the chat list.
    var contentInsets = UIEdgeInsets.zero {
      didSet {
        guard isViewLoaded, contentInsets != oldValue else { return }
        collectionView.contentInset = contentInsets
        collectionView.verticalScrollIndicatorInsets = contentInsets
      }
    }

    init(model: HermesSessionsModel, colors: ChatListColors) {
      self.model = model
      self.colors = colors
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func present(
      _ presented: UIViewController, animated: Bool, completion: (() -> Void)? = nil
    ) {
      recordOpened(presented)
      super.present(presented, animated: animated, completion: completion)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      var list = UICollectionLayoutListConfiguration(appearance: .plain)
      list.showsSeparators = false
      list.backgroundColor = .clear
      collectionView = UICollectionView(
        frame: view.bounds, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: list))
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.contentInsetAdjustmentBehavior = .never
      collectionView.contentInset = contentInsets
      collectionView.verticalScrollIndicatorInsets = contentInsets
      collectionView.alwaysBounceVertical = true
      collectionView.delegate = self
      collectionView.scrollsToTop = scrollsToTop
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

      let cell = UICollectionView.CellRegistration<HermesRowCell, String> { [weak self] cell, _, id in
        guard let self, let row = self.model.row(id) else { return }
        cell.show(
          row, first: id == self.firstHeader, strings: self.strings, colors: self.colors,
          model: self.model, menus: self.menus)
      }
      let scheduled = UICollectionView.CellRegistration<HermesScheduledAgentsCell, String> {
        [weak self] cell, _, id in
        guard let self, case .scheduledAgents(let summary)? = self.model.row(id) else { return }
        cell.show(summary, strings: self.strings, colors: self.colors)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        [weak self] collectionView, indexPath, id in
        if case .scheduledAgents? = self?.model.row(id) {
          return collectionView.dequeueConfiguredReusableCell(using: scheduled, for: indexPath, item: id)
        }
        return collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }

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

      model.$sections
        .sink { [weak self] sections in self?.apply(sections) }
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
      model.$notice
        .compactMap { $0 }
        .receive(on: RunLoop.main)
        .sink { [weak self] notice in
          self?.menus.say(notice) { self?.model.notice = nil }
        }
        .store(in: &watching)
      model.$searchState.combineLatest(model.$searchRefusal)
        .map { ($0, $0 == .failed ? $1 : nil) }.removeDuplicates(by: ==)
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] state, refusal in self?.announce(state, refusal) }
        .store(in: &watching)
      restyle()
    }

    private func restyle() {
      guard isViewLoaded else { return }
      menus.strings = strings
      menus.colors = colors
      view.tintColor = colors.primary
      failedLabel.textColor = colors.secondary
      retry.setTitle(strings.retry, for: .normal)
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
      showContent()
    }

    private func showContent() {
      let content = model.content
      collectionView.isHidden = content != .rows
      if content == .loading { status.startAnimating() } else { status.stopAnimating() }
      let refusal = if case .failed = content { model.loadRefusal } else { AlwaysRefusal?.none }
      failedLabel.text = refusal?.words(strings) ?? strings.hermesConversationsLoadError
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

    private func apply(_ sections: [HermesListSection]) {
      firstHeader = sections.first?.rows.first { if case .header = $0 { true } else { false } }?.id
      var snapshot = NSDiffableDataSourceSnapshot<HermesListSection.Kind, String>()
      for section in sections {
        snapshot.appendSections([section.kind])
        snapshot.appendItems(section.rows.map(\.id), toSection: section.kind)
      }
      let shown = Set(dataSource.snapshot().itemIdentifiers)
      let redrawn = model.changedRows.filter { shown.contains($0) }
      if !redrawn.isEmpty { snapshot.reconfigureItems(Array(redrawn)) }
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Says what a search found when nothing on screen moves VoiceOver to it.
    private func announce(_ state: HermesSessionsModel.SearchState, _ refusal: AlwaysRefusal?) {
      guard state == model.searchState, refusal == model.searchRefusal else { return }
      let said: String? =
        switch state {
        case .empty: strings.noResults
        case .failed: refusal?.words(strings) ?? strings.hermesConversationsLoadError
        default: nil
        }
      if let said { UIAccessibility.post(notification: .announcement, argument: said) }
    }

    // MARK: Rows

    private func line(at indexPath: IndexPath) -> HermesSessionLine? {
      guard let id = dataSource.itemIdentifier(for: indexPath), case .session(let line)? = model.row(id)
      else { return nil }
      return line
    }

    /// Sessions, bots and rooms open, Scheduled Agents opens its sheet, and
    /// the Bots, Rooms and Archived headers open and close; the other rows take no tap
    /// (their buttons do). A row refused the highlight is never selected
    /// either.
    private func takesTap(_ indexPath: IndexPath) -> Bool {
      guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
      switch model.row(id) {
      case .session?, .bot?, .room?, .scheduledAgents?, .header(_, _, _?, _)?: return true
      default: return false
      }
    }

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath)
      -> Bool
    { takesTap(indexPath) }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath)
      -> Bool
    { takesTap(indexPath) }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: false)
      guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
      let model = model
      switch model.row(id) {
      case .session(let line)?: Task { await model.open(line.session.id) }
      case .bot(let line)?: Task { await model.openBot(line.bot.name) }
      case .room(let line)?: Task { await model.openRoom(line.room.id) }
      case .scheduledAgents?: Task { await model.openScheduledAgents() }
      case .header(.bots, _, _?, _)?: model.toggleBots()
      case .header(.rooms, _, _?, _)?: model.toggleRooms()
      case .header(_, _, _?, _)?: model.toggleArchived()
      default: break
      }
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard indexPaths.count == 1, let line = line(at: indexPaths[0]) else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        self?.menus.menu(line.session, line.actions)
      }
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfiguration configuration: UIContextMenuConfiguration,
      highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
      HermesRowMenus.preview(of: collectionView.cellForItem(at: indexPath))
    }

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfiguration configuration: UIContextMenuConfiguration,
      dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
      HermesRowMenus.preview(of: collectionView.cellForItem(at: indexPath))
    }
  }

  /// A row of the Hermes history, laid out as the chat list's rows are
  /// (`SidebarRowCell`): a highlight inset by the gutter with 12 pt corners,
  /// content 24 pt in; headers 16 pt in with their counts.
  final class HermesRowCell: UICollectionViewListCell {
    private var row: HermesListRow?
    private var strings = ConduitStrings(languageTag: nil)
    private var colors: ChatListColors?
    private weak var model: HermesSessionsModel?
    private weak var menus: HermesRowMenus?
    private var selectedRow = false

    private let highlight = UIView()
    private let line = UIStackView()
    private let glyph = UIImageView(image: UIImage(systemName: "chevron.down"))
    private let face = HermesBotFaceView()
    private let roomFaces = HermesRoomFacesView()
    private let title = UILabel()
    /// A room's "N bots · time", under its name.
    private let subtitle = UILabel()
    private let texts = UIStackView()
    private let count = UILabel()
    private let pin = UIImageView(image: UIImage(systemName: "pin.fill"))
    /// A room's unread mark, as the chat list draws it.
    private let dot = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    /// Show (scheduled runs) and Retry (archived sessions, the sessions).
    private let button = UIButton(configuration: .tinted())
    /// The Rooms header's "+", laid over its trailing end as the chat list
    /// lays New Folder, and the header's own element for VoiceOver beside it.
    private let add = UIButton(configuration: .plain())
    private lazy var headerElement = ActivatingElement(accessibilityContainer: self)

    private var lineLeading: NSLayoutConstraint!
    private var lineTrailing: NSLayoutConstraint!
    private var lineTop: NSLayoutConstraint!
    private var lineBottom: NSLayoutConstraint!
    private var leastHeight: NSLayoutConstraint!
    private var centred: NSLayoutConstraint!
    private var glyphWidth: NSLayoutConstraint!

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundConfiguration = .clear()
      for view in [highlight, line] {
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
      }
      highlight.layer.cornerRadius = SidebarMetrics.highlightRadius
      highlight.layer.cornerCurve = .continuous
      glyph.contentMode = .center
      title.adjustsFontForContentSizeCategory = true
      title.lineBreakMode = .byTruncatingTail
      subtitle.adjustsFontForContentSizeCategory = true
      subtitle.lineBreakMode = .byTruncatingTail
      subtitle.font = Self.font(15, .regular, .subheadline)
      texts.axis = .vertical
      texts.spacing = 2
      texts.addArrangedSubview(title)
      texts.addArrangedSubview(subtitle)
      texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
      texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      dot.layer.cornerRadius = SidebarMetrics.dot / 2
      count.adjustsFontForContentSizeCategory = true
      button.configuration?.buttonSize = .small
      for mark in [count, pin, spinner, button] as [UIView] {
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        mark.setContentHuggingPriority(.required, for: .horizontal)
      }
      button.addAction(
        UIAction { [weak self] _ in
          guard let self, let model = self.model else { return }
          switch self.row {
          case .hiddenRuns?: Task { await model.showScheduledRuns() }
          case .archivedFailed?: model.retryArchived()
          case .botsFailed?: model.retryBots()
          case .roomsFailed?: model.retryRooms()
          case .sessionsFailed?: model.retry()
          default: break
          }
        }, for: .primaryActionTriggered)
      add.translatesAutoresizingMaskIntoConstraints = false
      add.isHidden = true
      add.addAction(
        UIAction { [weak self] _ in
          guard let model = self?.model else { return }
          Task { await model.newRoom() }
        }, for: .primaryActionTriggered)
      contentView.addSubview(add)
      line.axis = .horizontal
      line.alignment = .center
      line.spacing = SidebarMetrics.gap
      for view in [glyph, face, roomFaces, texts, count, pin, dot, spinner, button] as [UIView] {
        line.addArrangedSubview(view)
      }
      lineLeading = line.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
      lineTrailing = contentView.trailingAnchor.constraint(equalTo: line.trailingAnchor)
      lineTop = line.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor)
      lineBottom = contentView.bottomAnchor.constraint(greaterThanOrEqualTo: line.bottomAnchor)
      leastHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
      // Below required, so the stack view can fold a hidden chevron to nothing.
      glyphWidth = glyph.widthAnchor.constraint(equalToConstant: 0)
      glyphWidth.priority = .init(999)
      centred = line.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
      centred.priority = .defaultHigh
      NSLayoutConstraint.activate([
        highlight.leadingAnchor.constraint(
          equalTo: contentView.leadingAnchor, constant: SidebarMetrics.gutter),
        contentView.trailingAnchor.constraint(
          equalTo: highlight.trailingAnchor, constant: SidebarMetrics.gutter),
        highlight.topAnchor.constraint(equalTo: contentView.topAnchor, constant: SidebarMetrics.rowGap),
        contentView.bottomAnchor.constraint(
          equalTo: highlight.bottomAnchor, constant: SidebarMetrics.rowGap),
        lineLeading, lineTrailing, lineTop, lineBottom, leastHeight, centred, glyphWidth,
        contentView.trailingAnchor.constraint(
          equalTo: add.trailingAnchor, constant: SidebarMetrics.contentInset),
        add.widthAnchor.constraint(equalToConstant: SidebarMetrics.button),
        add.topAnchor.constraint(equalTo: contentView.topAnchor),
        add.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      ])
      // Below required, so the stack view can fold a hidden dot to nothing.
      let dotSizes = [
        dot.widthAnchor.constraint(equalToConstant: SidebarMetrics.dot),
        dot.heightAnchor.constraint(equalToConstant: SidebarMetrics.dot),
      ]
      for size in dotSizes { size.priority = .init(999) }
      NSLayoutConstraint.activate(dotSizes)
    }

    /// The header's element for VoiceOver covers it but for its "+".
    override func layoutSubviews() {
      super.layoutSubviews()
      guard !add.isHidden else { return }
      let button = add.convert(add.bounds, to: self)
      var frame = bounds
      if effectiveUserInterfaceLayoutDirection == .rightToLeft {
        frame.origin.x = button.maxX
        frame.size.width = bounds.width - button.maxX
      } else {
        frame.size.width = button.minX
      }
      headerElement.accessibilityFrameInContainerSpace = frame
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The row's own height, under the least height a list cell otherwise
    /// keeps, as the chat list's rows have it.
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
      _ row: HermesListRow, first: Bool, strings: ConduitStrings, colors: ChatListColors,
      model: HermesSessionsModel?, menus: HermesRowMenus?
    ) {
      let previous = self.row
      self.row = row
      self.strings = strings
      self.colors = colors
      self.model = model
      self.menus = menus
      configure(first: first, turning: previous)
    }

    /// A session's menu, for VoiceOver: built when it asks.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
      get {
        guard case .session(let line)? = row, let menus else { return nil }
        return menus.accessibilityActions(line.session, line.actions)
      }
      set {}
    }

    override var isHighlighted: Bool {
      didSet { paintHighlight() }
    }

    /// The panel's own colour under the lifted row.
    var liftBackground: UIColor { colors?.background ?? .systemBackground }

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

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight, _ style: UIFont.TextStyle)
      -> UIFont
    {
      UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    /// A section header's title and count (`labelLargeStyle` and
    /// `labelMediumStyle` in the app's Apple type scale).
    static let headerTitleSize: CGFloat = 16
    static let headerCountSize: CGFloat = 13

    // swiftlint:disable:next function_body_length
    private func configure(first: Bool, turning previous: HermesListRow?) {
      guard let row, let colors else { return }
      for view in [glyph, face, roomFaces, subtitle, count, pin, dot, spinner, button, add] as [UIView] {
        view.isHidden = true
      }
      spinner.stopAnimating()
      glyph.transform = .identity
      title.isHidden = false
      texts.isHidden = false
      title.textAlignment = .natural
      title.numberOfLines = 1
      title.textColor = colors.foreground
      title.font = Self.font(SidebarMetrics.titleSize, .regular, .body)
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
      title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      count.setContentHuggingPriority(.required, for: .horizontal)
      count.textAlignment = .natural
      var leading = SidebarMetrics.contentInset
      var trailing = SidebarMetrics.contentInset
      var least = SidebarMetrics.rowHeight + 2 * SidebarMetrics.rowGap
      var padding = SidebarMetrics.rowGap + SidebarMetrics.gap
      var isHeader = false
      selectedRow = false
      highlight.isHidden = false
      isAccessibilityElement = true
      accessibilityElements = nil
      accessibilityTraits = .button
      accessibilityValue = nil
      accessibilityLabel = nil
      if #available(iOS 18, *) { accessibilityExpandedStatus = .unsupported }

      switch row {
      case .session(let sessionLine):
        selectedRow = sessionLine.selected
        title.text = sessionLine.title ?? strings.hermesSessionUntitled
        if sessionLine.showsPin {
          pin.isHidden = false
          pin.tintColor = colors.secondary
          pin.preferredSymbolConfiguration = .init(pointSize: 12, weight: .regular)
        }
        if sessionLine.busy {
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
        }
        var spoken = [title.text ?? ""]
        if sessionLine.showsPin { spoken.append(strings.pinned) }
        if sessionLine.session.running { spoken.append(strings.chatComparisonSlotResponding) }
        accessibilityLabel = spoken.joined(separator: ", ")
        if selectedRow { accessibilityTraits.insert(.selected) }

      case .bot(let botLine):
        // As Flutter's `HermesBotTile`: the face, 16 pt before the title,
        // which is semibold while the bot's chat shows, and the spinner
        // while it opens. No menu: Flutter's row has none.
        selectedRow = botLine.selected
        face.isHidden = false
        face.show(
          HermesFace(shape: botLine.face, color: botLine.color),
          picture: model?.picture(botLine.bot.name))
        line.setCustomSpacing(HermesBotFaceView.gap, after: face)
        title.text = botLine.title
        title.font = Self.font(
          SidebarMetrics.titleSize, botLine.selected ? .semibold : .regular, .body)
        if botLine.opening {
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
          accessibilityValue = strings.loadingShort
        }
        accessibilityLabel = botLine.title
        if selectedRow { accessibilityTraits.insert(.selected) }

      case .room(let roomLine):
        // As Flutter's `HermesRoomTile`: the faces, its name over "N bots ·
        // time"; and the Mac's marks at the trailing end, the spinner while
        // its bots work, else the unread dot (the chat list's), with the
        // name in the stronger weight. No menu: Flutter's row has none.
        selectedRow = roomLine.selected
        roomFaces.isHidden = false
        roomFaces.show(roomLine.faces) { [weak model] in model?.picture($0) }
        line.setCustomSpacing(HermesBotFaceView.gap, after: roomFaces)
        title.text = roomLine.title
        title.font = Self.font(
          SidebarMetrics.titleSize, roomLine.selected || roomLine.unread ? .semibold : .regular, .body)
        subtitle.isHidden = false
        subtitle.text = Self.roomSubtitle(roomLine.room, strings: strings)
        subtitle.textColor = colors.secondary
        padding = SidebarMetrics.rowGap + 4
        if roomLine.working {
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
        } else if roomLine.unread {
          dot.isHidden = false
          dot.backgroundColor = colors.foreground
        }
        var spoken = [subtitle.text ?? ""]
        if roomLine.unread { spoken.append(strings.chatUnreadState) }
        if roomLine.needsYou { spoken.append(strings.hermesRoomNeedsYou) }
        if roomLine.working { spoken.append(strings.hermesRoomWorking) }
        accessibilityLabel = roomLine.title
        accessibilityValue = spoken.joined(separator: ", ")
        if selectedRow { accessibilityTraits.insert(.selected) }

      case .header(let kind, let total, let open, let adds):
        isHeader = true
        highlight.isHidden = true
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset
        least = 0
        lineTop.constant = first ? SidebarMetrics.firstHeaderTop : SidebarMetrics.headerTop
        // As the Flutter Hermes tab's `_SectionHeader`: the title in
        // labelLarge, bold, and the count 8 pt after it in labelMedium,
        // semibold, both in the secondary text colour.
        title.text = sectionTitle(kind)
        title.textColor = colors.secondary
        title.font = Self.font(Self.headerTitleSize, .bold, .subheadline)
        if let total {
          // The count takes the rest of the line, its digits drawn from its
          // leading edge, so they sit right after the title.
          count.isHidden = false
          count.text = NumberFormatter.localizedString(from: NSNumber(value: total), number: .decimal)
          count.font = Self.font(Self.headerCountSize, .semibold, .subheadline)
          count.textColor = colors.secondary
          count.setContentHuggingPriority(.defaultLow, for: .horizontal)
          title.setContentHuggingPriority(.required, for: .horizontal)
          title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
          line.setCustomSpacing(SidebarMetrics.gap, after: title)
        }
        accessibilityLabel = [title.text, count.isHidden ? nil : count.text].compactMap { $0 }
          .joined(separator: ", ")
        accessibilityTraits = .header
        if let open {
          // The chevron before the title, pointing down while open and
          // toward the trailing edge while closed, turning as it changes.
          glyph.isHidden = false
          glyph.tintColor = colors.secondary
          glyph.preferredSymbolConfiguration = .init(font: title.font, scale: .small)
          glyphWidth.constant = UIFontMetrics(forTextStyle: .subheadline).scaledValue(
            for: SidebarMetrics.headerChevronColumn)
          line.setCustomSpacing(SidebarMetrics.headerChevronGap, after: glyph)
          let closed = CGAffineTransform(
            rotationAngle: effectiveUserInterfaceLayoutDirection == .rightToLeft ? .pi / 2 : -.pi / 2)
          let turned: CGAffineTransform = open ? .identity : closed
          if case .header(kind, _, let wasOpen?, _)? = previous, wasOpen != open,
            !UIAccessibility.isReduceMotionEnabled
          {
            glyph.transform = open ? closed : .identity
            UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) {
              self.glyph.transform = turned
            }
          } else {
            glyph.transform = turned
          }
          accessibilityTraits = [.header, .button]
          if #available(iOS 18, *) {
            accessibilityExpandedStatus = open ? .expanded : .collapsed
          } else {
            accessibilityValue = open ? strings.chatListSectionExpanded : strings.chatListSectionCollapsed
          }
        }
        if adds {
          trailing = SidebarMetrics.gap + SidebarMetrics.button + SidebarMetrics.contentInset
          showAdd(colors: colors)
        }

      case .hiddenRuns(let total):
        note(strings.hermesScheduledRunsHidden(count: total), color: colors.secondary)
        padding = 4
        least = 0
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset
        withButton(strings.hermesShowScheduledRunsAction)

      case .sessionsFailed:
        note(
          model?.loadRefusal?.words(strings) ?? strings.hermesConversationsLoadError,
          color: colors.secondary)
        padding = 12
        least = 0
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset
        withButton(strings.retry)

      case .archivedFailed, .botsFailed, .roomsFailed:
        let words =
          switch row {
          case .botsFailed: strings.hermesBotsLoadError
          case .roomsFailed: strings.hermesRoomsLoadError
          default: strings.hermesArchivedLoadError
          }
        note(words, color: colors.destructive)
        padding = 4
        least = 0
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset
        withButton(strings.retry)

      case .titlesOnly(let why):
        note(
          why == .unreachable
            ? strings.hermesSearchTitlesOnlyUnreachable : strings.hermesSearchTitlesOnlyNoServerSearch,
          color: colors.secondary)
        padding = 12
        least = 0
        leading = SidebarMetrics.headerInset
        trailing = SidebarMetrics.headerInset

      case .empty:
        note(strings.hermesNoConversationsMessage, color: colors.secondary)
        title.textAlignment = .center
        padding = 16

      case .scheduledAgents:
        // Drawn by `HermesScheduledAgentsCell`.
        break

      case .searchStatus(let state, _):
        padding = 16
        highlight.isHidden = true
        if state == .searching {
          title.isHidden = true
          texts.isHidden = true
          spinner.isHidden = false
          spinner.color = colors.primary
          spinner.startAnimating()
          isAccessibilityElement = false
        } else {
          note(
            state == .failed
              ? model?.searchRefusal?.words(strings) ?? strings.hermesConversationsLoadError
              : strings.noResults,
            color: colors.secondary)
          title.textAlignment = .center
        }
      }

      if !isHeader {
        lineTop.constant = padding
        if glyph.isHidden { line.setCustomSpacing(SidebarMetrics.gap, after: glyph) }
      }
      lineLeading.constant = leading
      lineTrailing.constant = trailing
      lineBottom.constant = isHeader ? SidebarMetrics.headerBottom : padding
      leastHeight.constant = least
      // A header sits 20 pt under what is above it and 4 pt over its rows;
      // centring it would make the cell grow until both gaps were the larger.
      centred.isActive = !isHeader
      paintHighlight()
      // The row speaks for itself; its symbols and spinner are drawn for the
      // eye only.
      line.accessibilityElementsHidden = isAccessibilityElement
    }

    /// A row that only says something.
    private func note(_ text: String, color: UIColor) {
      highlight.isHidden = true
      title.text = text
      title.textColor = color
      title.numberOfLines = 0
      title.font = Self.font(15, .regular, .subheadline)
      accessibilityLabel = text
      accessibilityTraits = .staticText
    }

    /// "+" at the Rooms header's trailing end, as the chat list draws New
    /// Folder on the Folders header. The header is then two elements for
    /// VoiceOver: itself, which opens and closes, and New Room.
    private func showAdd(colors: ChatListColors) {
      add.isHidden = false
      var button = UIButton.Configuration.plain()
      button.image = UIImage(systemName: "plus")
      button.preferredSymbolConfigurationForImage = .init(pointSize: SidebarMetrics.newFolderSymbol)
      button.baseForegroundColor = colors.secondary
      button.contentInsets = NSDirectionalEdgeInsets(
        top: lineTop.constant - SidebarMetrics.headerBottom, leading: 0, bottom: 0, trailing: 0)
      add.configuration = button
      add.accessibilityLabel = strings.hermesRoomNew
      headerElement.accessibilityLabel = accessibilityLabel
      headerElement.accessibilityTraits = accessibilityTraits
      headerElement.accessibilityValue = accessibilityValue
      if #available(iOS 18, *) {
        headerElement.accessibilityExpandedStatus = accessibilityExpandedStatus
      }
      headerElement.onActivate = { [weak self] in self?.model?.toggleRooms() }
      isAccessibilityElement = false
      accessibilityElements = [headerElement, add]
      setNeedsLayout()
    }

    /// A room's "N bots · time": when it was last active by the core's rule
    /// (`hermesRoomActivity`), in the app's language.
    static func roomSubtitle(_ room: HermesRoomDto, strings: ConduitStrings, now: Date = Date())
      -> String
    {
      var parts = [strings.hermesRoomBotCount(count: room.members.count)]
      if let ms = room.updatedAtMs {
        let at = Date(timeIntervalSince1970: Double(ms) / 1000)
        let locale = Locale(identifier: strings.localization)
        let style: Date.FormatStyle? =
          switch hermesRoomActivity(at, now: now) {
          case .time: Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
          case .yesterday: nil
          case .weekday: Date.FormatStyle(locale: locale).weekday(.abbreviated)
          case .date: Date.FormatStyle(locale: locale).month(.abbreviated).day()
          }
        parts.append(style.map { at.formatted($0) } ?? strings.yesterday)
      }
      return parts.joined(separator: " · ")
    }

    /// The note and its button, each its own element for VoiceOver.
    private func withButton(_ label: String) {
      button.isHidden = false
      button.configuration?.title = label
      button.tintColor = colors?.primary
      isAccessibilityElement = false
      accessibilityElements = [title, button]
    }

    private func sectionTitle(_ kind: HermesListSection.Kind) -> String {
      switch kind {
      case .bots: strings.hermesBotsTitle
      case .rooms: strings.hermesRoomsTitle
      case .pinned: strings.pinned
      case .archived: strings.archived
      default: strings.hermesConversationsTitle
      }
    }
  }

  /// A bot's face, as Flutter's `HermesBotAvatar` draws it in a sidebar row:
  /// `side` points, whatever the text size, its picture with 6 pt corners
  /// when it has one, else its shape in its colour with two eyes. Drawn for
  /// the eye only: the row speaks for it.
  final class HermesBotFaceView: UIView {
    static let side: CGFloat = 32
    /// Between the face and the title (`Spacing.md`).
    static let gap: CGFloat = 16

    let side: CGFloat
    private let body = CAShapeLayer()
    private let eyes = CAShapeLayer()
    private let shines = CAShapeLayer()
    private let picture = UIImageView()
    private var drawn: (HermesBotFaceShape, UInt32)?

    /// A face for a row's stack, sized by its constraints; `placed`, one
    /// whose frame its container sets.
    init(side: CGFloat = HermesBotFaceView.side, placed: Bool = false) {
      self.side = side
      super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
      for shape in [body, eyes, shines] { layer.addSublayer(shape) }
      picture.contentMode = .scaleAspectFill
      picture.clipsToBounds = true
      picture.layer.cornerRadius = 6
      picture.layer.cornerCurve = .continuous
      picture.frame = CGRect(x: 0, y: 0, width: side, height: side)
      addSubview(picture)
      isAccessibilityElement = false
      guard !placed else { return }
      setContentHuggingPriority(.required, for: .horizontal)
      setContentCompressionResistancePriority(.required, for: .horizontal)
      // Below required: hidden in a row's stack (a session's row, a
      // header), the stack holds its width at zero.
      let width = widthAnchor.constraint(equalToConstant: side)
      width.priority = .init(999)
      NSLayoutConstraint.activate([
        width,
        heightAnchor.constraint(equalToConstant: side),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ face: HermesFace, picture image: CGImage?) {
      picture.isHidden = image == nil
      for shape in [body, eyes, shines] { shape.isHidden = image != nil }
      picture.image = image.map { UIImage(cgImage: $0) }
      guard image == nil else { return }
      let drawing = (face.shape, face.color)
      guard drawn.map({ $0 != drawing }) ?? true else { return }
      drawn = drawing
      body.path = hermesBotFaceBody(face.shape, size: side)
      let (eyePaths, shinePaths) = hermesBotFaceEyes(face.shape, size: side)
      eyes.path = eyePaths
      shines.path = shinePaths
      let dark = hermesBotFaceIsDark(face.color)
      body.fillColor = Self.color(face.color, alpha: 1)
      eyes.fillColor = dark ? Self.color(0xe8dcc3, alpha: 1) : Self.color(0, alpha: 0xd9 / 255)
      shines.fillColor =
        dark ? Self.color(0, alpha: 0x99 / 255) : Self.color(0xffffff, alpha: 0xd9 / 255)
    }

    /// The bot's own colours, the same in light and dark, like a model's
    /// logo.
    private static func color(_ rgb: UInt32, alpha: CGFloat) -> CGColor {
      CGColor(
        srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255,
        blue: CGFloat(rgb & 0xff) / 255, alpha: alpha)
    }
  }

  /// A room's picture, as Flutter's `HermesRoomAvatarStack` draws it: up to
  /// three of its bots' faces overlapping in a 32 pt square, whatever the
  /// text size. Drawn for the eye only: the row speaks for it.
  final class HermesRoomFacesView: UIView {
    static let side = HermesBotFaceView.side
    private var faces: [HermesBotFaceView] = []

    override init(frame: CGRect) {
      super.init(frame: frame)
      isAccessibilityElement = false
      setContentHuggingPriority(.required, for: .horizontal)
      setContentCompressionResistancePriority(.required, for: .horizontal)
      // Below required: hidden in a row's stack, the stack holds its width
      // at zero.
      let width = widthAnchor.constraint(equalToConstant: Self.side)
      width.priority = .init(999)
      NSLayoutConstraint.activate([width, heightAnchor.constraint(equalToConstant: Self.side)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ shown: [HermesFace], picture: (String) -> CGImage?) {
      let whole = Self.side
      // One fills the square; two take two thirds each, corner to corner;
      // three a little over half, one above two.
      let side = shown.count < 2 ? whole : whole * (shown.count == 2 ? 0.66 : 0.56)
      if faces.count != shown.count || faces.first?.side != side {
        faces.forEach { $0.removeFromSuperview() }
        faces = shown.map { _ in HermesBotFaceView(side: side, placed: true) }
        faces.forEach(addSubview)
      }
      let far = whole - side
      let origins: [CGPoint] =
        switch shown.count {
        case 2: [.zero, CGPoint(x: far, y: far)]
        case 3: [CGPoint(x: far / 2, y: 0), CGPoint(x: 0, y: far), CGPoint(x: far, y: far)]
        default: [.zero]
        }
      for (index, face) in shown.enumerated() {
        faces[index].frame = CGRect(origin: origins[index], size: CGSize(width: side, height: side))
        faces[index].show(face, picture: face.picture.flatMap(picture))
      }
    }
  }

  /// Scheduled Agents, as the Flutter Hermes tab's `_ScheduledAgentsTile`
  /// draws it: its mark, the title over what the schedules are, their count
  /// and a chevron, in a row as tall as the chat list's destinations. A tap
  /// opens the jobs sheet; VoiceOver reads the title and what it says under
  /// it.
  final class HermesScheduledAgentsCell: UICollectionViewListCell {
    private var colors: ChatListColors?
    private let highlight = UIView()
    private let mark = UIImageView(image: UIImage(systemName: "calendar.badge.clock"))
    private let title = UILabel()
    private let subtitle = UILabel()
    private let count = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundConfiguration = .clear()
      highlight.translatesAutoresizingMaskIntoConstraints = false
      highlight.layer.cornerRadius = SidebarMetrics.highlightRadius
      highlight.layer.cornerCurve = .continuous
      contentView.addSubview(highlight)
      mark.contentMode = .center
      mark.preferredSymbolConfiguration = .init(pointSize: SidebarMetrics.destinationSymbol)
      chevron.preferredSymbolConfiguration = .init(pointSize: 13, weight: .semibold)
      for label in [title, subtitle, count] {
        label.adjustsFontForContentSizeCategory = true
      }
      title.font = Self.font(SidebarMetrics.titleSize, .semibold, .body)
      subtitle.font = Self.font(15, .regular, .subheadline)
      // A refusal's sentence is longer than the row's other subtitles: it
      // wraps, and the row grows to fit it.
      subtitle.numberOfLines = 0
      count.font = Self.font(13, .semibold, .subheadline)
      for view in [count, chevron] as [UIView] {
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .horizontal)
      }
      let words = UIStackView(arrangedSubviews: [title, subtitle])
      words.axis = .vertical
      words.spacing = 2
      let line = UIStackView(arrangedSubviews: [mark, words, count, chevron])
      line.axis = .horizontal
      line.alignment = .center
      line.spacing = SidebarMetrics.gap
      line.setCustomSpacing(SidebarMetrics.destinationGap, after: mark)
      line.translatesAutoresizingMaskIntoConstraints = false
      line.accessibilityElementsHidden = true
      contentView.addSubview(line)
      let padding: CGFloat = 8
      NSLayoutConstraint.activate([
        highlight.leadingAnchor.constraint(
          equalTo: contentView.leadingAnchor, constant: SidebarMetrics.gutter),
        contentView.trailingAnchor.constraint(
          equalTo: highlight.trailingAnchor, constant: SidebarMetrics.gutter),
        highlight.topAnchor.constraint(equalTo: contentView.topAnchor, constant: SidebarMetrics.rowGap),
        contentView.bottomAnchor.constraint(
          equalTo: highlight.bottomAnchor, constant: SidebarMetrics.rowGap),
        mark.widthAnchor.constraint(equalToConstant: SidebarMetrics.destinationColumn),
        line.leadingAnchor.constraint(
          equalTo: contentView.leadingAnchor, constant: SidebarMetrics.contentInset),
        contentView.trailingAnchor.constraint(
          equalTo: line.trailingAnchor, constant: SidebarMetrics.contentInset),
        line.topAnchor.constraint(
          equalTo: contentView.topAnchor, constant: SidebarMetrics.rowGap + padding),
        contentView.bottomAnchor.constraint(
          equalTo: line.bottomAnchor, constant: SidebarMetrics.rowGap + padding),
      ])
      isAccessibilityElement = true
      accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The row's own height, as the other rows have it.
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

    override var isHighlighted: Bool {
      didSet { highlight.backgroundColor = isHighlighted ? colors?.pressed : .clear }
    }

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight, _ style: UIFont.TextStyle)
      -> UIFont
    {
      UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    /// What the row says under its title, in the words Flutter's row uses.
    static func words(_ summary: HermesSchedulesSummary, strings: ConduitStrings) -> String {
      if let refusal = summary.refusal { return refusal.words(strings) }
      return switch summary.kind {
      case .loading: strings.hermesSchedulesLoading
      case .unavailable: strings.hermesSchedulesUnavailable
      case .none: strings.hermesNoSchedulesYet
      case .active: strings.hermesSchedulesSummary(active: summary.active, total: summary.total)
      }
    }

    func show(_ summary: HermesSchedulesSummary, strings: ConduitStrings, colors: ChatListColors) {
      self.colors = colors
      mark.tintColor = colors.foreground
      title.text = strings.hermesScheduledAgentsTitle
      title.textColor = colors.foreground
      subtitle.text = Self.words(summary, strings: strings)
      subtitle.textColor = colors.secondary
      // The count of every schedule, as Flutter's row has it beside the
      // words once there are any.
      count.isHidden = summary.total == 0
      count.text = NumberFormatter.localizedString(from: NSNumber(value: summary.total), number: .decimal)
      count.textColor = colors.secondary
      chevron.tintColor = colors.secondary
      highlight.backgroundColor = isHighlighted ? colors.pressed : .clear
      accessibilityLabel = title.text
      accessibilityValue = subtitle.text
    }
  }

  /// A session row's context menu, VoiceOver actions and the prompts they
  /// lead to, as the Flutter sidebar's Hermes rows offer them
  /// (`hermes_session_tile.dart`); the chat page's More uses its items for
  /// the open session.
  @MainActor
  final class HermesRowMenus {
    private weak var target: HermesRowActing?
    weak var presenter: UIViewController?
    /// How the native chat page presents a prompt: over whatever is up over
    /// it already. Nil: from `presenter`.
    var presentOnTop: ((UIViewController) -> Void)?
    var strings = ConduitStrings(languageTag: nil)
    var colors: ChatListColors?

    init(target: HermesRowActing, presenter: UIViewController) {
      self.target = target
      self.presenter = presenter
    }

    func menu(_ session: HermesSessionDto, _ actions: [HermesRowAction]) -> UIMenu {
      UIMenu(children: actions.map { element($0, session) })
    }

    /// One action of a session's menu, as its row's menu has it.
    func element(_ action: HermesRowAction, _ session: HermesSessionDto) -> UIMenuElement {
      let (title, symbol) = label(action)
      return UIAction(
        title: title, image: UIImage(systemName: symbol),
        attributes: action == .delete ? .destructive : []
      ) { [weak self] _ in self?.perform(action, session) }
    }

    /// The menu as VoiceOver's actions on the row.
    func accessibilityActions(_ session: HermesSessionDto, _ actions: [HermesRowAction])
      -> [UIAccessibilityCustomAction]
    {
      actions.map { action in
        UIAccessibilityCustomAction(name: label(action).title) { [weak self] _ in
          guard let self else { return false }
          self.perform(action, session)
          return true
        }
      }
    }

    private func label(_ action: HermesRowAction) -> (title: String, symbol: String) {
      switch action {
      case .pin: (strings.pin, "pin")
      case .unpin: (strings.unpin, "pin.slash")
      case .archive: (strings.archive, "archivebox")
      case .unarchive: (strings.unarchive, "archivebox.fill")
      case .hide: (strings.hermesSessionHide, "eye.slash")
      case .fork: (strings.hermesSessionFork, "arrow.triangle.branch")
      case .rename: (strings.rename, "pencil")
      case .delete: (strings.delete, "trash")
      }
    }

    /// A context menu's lift in the shape of the row's highlight, inset from
    /// the list's sides, drawn on the panel's colour.
    static func preview(of cell: UICollectionViewCell?) -> UITargetedPreview? {
      guard let cell = cell as? HermesRowCell else { return nil }
      let parameters = UIPreviewParameters()
      parameters.visiblePath = cell.highlightPath
      parameters.backgroundColor = cell.liftBackground
      return UITargetedPreview(view: cell, parameters: parameters)
    }

    private func perform(_ action: HermesRowAction, _ session: HermesSessionDto) {
      guard let target else { return }
      let ref = session.ref
      switch action {
      case .pin: Task { await target.setPinned(ref, true) }
      case .unpin: Task { await target.setPinned(ref, false) }
      case .archive: Task { await target.setArchived(ref, true) }
      case .unarchive: Task { await target.setArchived(ref, false) }
      case .hide: Task { await target.hide(ref) }
      case .fork: Task { await target.fork(ref) }
      case .rename: promptRename(session)
      case .delete: confirmDelete(ref)
      }
    }

    private func confirmDelete(_ session: HermesSessionRef) {
      let alert = UIAlertController(
        title: strings.hermesSessionDeleteTitle, message: strings.hermesSessionDeleteMessage,
        preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: strings.delete, style: .destructive) { [weak target] _ in
          guard let target else { return }
          Task { await target.delete(session) }
        })
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      present(alert)
    }

    /// An alert with one text field, whose Save waits for text.
    private func promptRename(_ session: HermesSessionDto) {
      let alert = UIAlertController(
        title: strings.hermesSessionRenameTitle, message: nil, preferredStyle: .alert)
      let save = UIAlertAction(title: strings.save, style: .default) { [weak alert, weak target] _ in
        guard let target else { return }
        let name = alert?.textFields?.first?.text ?? ""
        Task { await target.rename(session.ref, to: name) }
      }
      let placeholder = strings.hermesSessionNameHint
      alert.addTextField { field in
        field.placeholder = placeholder
        field.text = session.title
        field.clearButtonMode = .whileEditing
        field.addAction(
          UIAction { [weak field] _ in
            save.isEnabled = !(field?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          }, for: .editingChanged)
      }
      save.isEnabled = !session.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      alert.addAction(save)
      alert.preferredAction = save
      present(alert)
    }

    func sayFailure(_ failure: HermesActionFailure, done: @escaping () -> Void) {
      say(Self.message(failure, strings), done: done)
    }

    static func message(_ failure: HermesActionFailure, _ strings: ConduitStrings) -> String {
      switch failure {
      case .update: strings.hermesSessionUpdateFailed
      case .fork: strings.hermesSessionForkFailed
      case .rename: strings.hermesSessionRenameFailed
      case .delete: strings.hermesSessionDeleteFailed
      case .refresh: strings.hermesConversationsLoadError
      case .refused(let refusal): refusal.words(strings)
      }
    }

    func say(_ notice: HermesActionNotice, done: @escaping () -> Void) {
      switch notice {
      case .hidden: say(strings.hermesSessionHiddenNotice, done: done)
      }
    }

    private func say(_ message: String, done: @escaping () -> Void) {
      let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.ok, style: .cancel) { _ in done() })
      present(alert)
    }

    private func present(_ controller: UIViewController) {
      if let presentOnTop {
        presentOnTop(controller)
        return
      }
      guard let presenter, presenter.viewIfLoaded?.window != nil else { return }
      presenter.present(controller, animated: true)
    }
  }

  /// The sliding sidebar's switcher at the bottom left
  /// (`AdaptiveFloatingTabBar` in `_SlidingSidebarBottomBar`): the chats'
  /// history (Open WebUI) and Hermes's, side by side on a platter as tall as
  /// the toolbar's buttons, the one shown on a tinted capsule. Glass from
  /// iOS 26, as the native tab bar Flutter shows there; a bordered capsule
  /// before, as Flutter's own bar.
  final class HistorySwitcher: UIView {
    var onChoose: ((SidebarHistory.Kind) -> Void)?

    private let platter: UIView
    private let indicator = UIView()
    private let chats = UIButton(type: .custom)
    private let hermes = UIButton(type: .custom)
    private var selected = SidebarHistory.Kind.chats
    private var colors: ChatListColors?

    /// A tab's width (`_kSlidingSidebarBackendWidth`).
    static let tabWidth: CGFloat = 72
    static var width: CGFloat { 2 * tabWidth }

    /// `chatsIcon` and `hermesIcon` are the Flutter tabs' own marks (their
    /// assets), drawn as templates; SF Symbols stand in without them.
    init(chatsIcon: UIImage?, hermesIcon: UIImage?) {
      if #available(iOS 26, *) {
        platter = UIVisualEffectView(effect: UIGlassEffect())
      } else {
        platter = UIView()
      }
      super.init(frame: .zero)
      platter.layer.cornerCurve = .continuous
      platter.clipsToBounds = true
      platter.isUserInteractionEnabled = false
      addSubview(platter)
      indicator.isUserInteractionEnabled = false
      indicator.layer.cornerCurve = .continuous
      addSubview(indicator)
      // The marks' sizes on Flutter's bar (`_kOpenWebUiTabIconSize`,
      // `kHermesTabIconSize`).
      let tabs: [(UIButton, SidebarHistory.Kind, UIImage?, String, CGFloat)] = [
        (chats, .chats, chatsIcon, "bubble.left.and.bubble.right", 22),
        (hermes, .hermes, hermesIcon, "sparkles", 17),
      ]
      for (button, kind, image, fallback, size) in tabs {
        let mark =
          image.map { Self.sized($0, to: size) }
          ?? UIImage(systemName: fallback, withConfiguration: UIImage.SymbolConfiguration(pointSize: size))
        button.setImage(mark?.withRenderingMode(.alwaysTemplate), for: .normal)
        button.addAction(
          UIAction { [weak self] _ in self?.onChoose?(kind) }, for: .primaryActionTriggered)
        addSubview(button)
      }
      // The brand's name, as Flutter's tab is labelled.
      chats.accessibilityLabel = "Open WebUI"
      accessibilityContainerType = .semanticGroup
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// An image drawn at `size` points on its longer side.
    private static func sized(_ image: UIImage, to size: CGFloat) -> UIImage {
      let longer = max(image.size.width, image.size.height)
      guard longer > 0 else { return image }
      let scale = size / longer
      let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
      return UIGraphicsImageRenderer(size: target).image { _ in
        image.draw(in: CGRect(origin: .zero, size: target))
      }
    }

    func restyle(strings: ConduitStrings, colors: ChatListColors) {
      self.colors = colors
      hermes.accessibilityLabel = strings.sidebarHermesTab
      if !(platter is UIVisualEffectView) {
        platter.backgroundColor = colors.background
        platter.layer.borderWidth = 1
      }
      paint()
    }

    func show(_ kind: SidebarHistory.Kind) {
      guard kind != selected else { return }
      selected = kind
      setNeedsLayout()
      paint()
    }

    private func paint() {
      guard let colors else { return }
      indicator.backgroundColor = colors.primary.withAlphaComponent(0.12)
      if !(platter is UIVisualEffectView) {
        platter.layer.borderColor = colors.plate.resolvedColor(with: traitCollection).cgColor
      }
      for (button, kind) in [(chats, SidebarHistory.Kind.chats), (hermes, .hermes)] {
        let on = kind == selected
        button.tintColor = on ? colors.primary : colors.secondary
        button.accessibilityTraits = on ? [.button, .selected] : .button
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      paint()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      platter.frame = bounds
      platter.layer.cornerRadius = bounds.height / 2
      let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let width = bounds.width / 2
      let order = rightToLeft ? [hermes, chats] : [chats, hermes]
      for (index, button) in order.enumerated() {
        button.frame = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
      }
      let shown = selected == .chats ? chats.frame : hermes.frame
      indicator.frame = shown.insetBy(dx: 4, dy: 4)
      indicator.layer.cornerRadius = indicator.bounds.height / 2
    }
  }
#endif
