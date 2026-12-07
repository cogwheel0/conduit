#if os(iOS)
  import Combine
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import SwiftUI
  import UIKit
  import os

  /// The chat list's rows in two toolkits over one `ChatListModel`, to
  /// measure which the native chat list should use (debug and profile
  /// builds only; nothing is wired: a tap only highlights, and the menus'
  /// items do nothing). Its English labels are debug text, not app strings.
  @MainActor
  public enum ChatListMeasureScreen {
    public enum Toolkit: Sendable {
      /// SwiftUI's `List`, with `Equatable` rows.
      case swiftUI
      /// `UICollectionView` with list cells and a diffable data source.
      case collectionView
    }

    /// The screen, talking to the host through `client`. `signposter` takes
    /// the model's and the view's intervals (`model.apply`, `view.apply`).
    public static func make(
      client: ScreenHostClient?,
      toolkit: Toolkit,
      signposter: OSSignposter = .disabled
    ) -> UIViewController {
      let model = ChatListModel(client: client, signposter: signposter)
      let applied = ViewApplySignpost(signposter)
      let controller: UIViewController
      switch toolkit {
      case .swiftUI:
        controller = SwiftUIChatListController(model: model, applied: applied)
        controller.navigationItem.title = "Chat list (SwiftUI)"
      case .collectionView:
        controller = CollectionChatListController(model: model, applied: applied)
        controller.navigationItem.title = "Chat list (UIKit)"
      }
      controller.navigationItem.largeTitleDisplayMode = .never
      return controller
    }

    /// Said where Retry could not help: no client, or a host of another
    /// protocol version.
    static let cannotReach = "Cannot reach the app"

    static func title(_ kind: ChatListSection.Kind) -> String? {
      switch kind {
      case .pinned: "Pinned"
      case .folders: "Folders"
      case .recent: "Recent"
      case .archived: nil
      }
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

  /// The "×20" bar button: twenty lists one after another, what twenty
  /// `chats.changed` cost. A run stops when its screen goes, so it cannot
  /// add to the next screen's measurement.
  @MainActor
  final class RelistControl {
    private var running: Task<Void, Never>?

    func button(for model: ChatListModel) -> UIBarButtonItem {
      UIBarButtonItem(
        title: "×20",
        primaryAction: UIAction { [weak self, weak model] _ in
          guard let self, let model else { return }
          self.running?.cancel()
          self.running = Task { await model.relist(times: 20) }
        })
    }

    func stop() {
      running?.cancel()
      running = nil
    }
  }

  // MARK: SwiftUI

  private final class SwiftUIChatListController: UIHostingController<ChatListMeasureView> {
    private var watching: AnyCancellable?
    private let relist = RelistControl()

    init(model: ChatListModel, applied: ViewApplySignpost) {
      super.init(rootView: ChatListMeasureView(model: model))
      watching = model.objectWillChange.sink { _ in applied.begin() }
      navigationItem.rightBarButtonItem = relist.button(for: model)
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if isMovingFromParent { relist.stop() }
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder: NSCoder) { nil }
  }

  struct ChatListMeasureView: View {
    @ObservedObject var model: ChatListModel
    private let palette = ConduitPalette.named(nil)
    private let strings = ConduitStrings(languageTag: nil)

    var body: some View {
      content
        .background(palette.color(.background).ignoresSafeArea())
        .foregroundStyle(palette.color(.foreground))
        .tint(palette.color(.primary))
    }

    @ViewBuilder
    private var content: some View {
      switch model.content {
      case .loading:
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      case .failed, .unreachable(canRetry: true):
        Button(strings.retry) { model.retry() }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .unreachable(canRetry: false):
        Text(ChatListMeasureScreen.cannotReach)
          .foregroundStyle(palette.color(.textSecondaryTone))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .rows:
        rows
      }
    }

    private var rows: some View {
      let colors = ArchivedRowColors.of(palette)
      return List {
        ForEach(model.sections) { section in
          Section {
            ForEach(section.rows) { row in
              ChatListLine(row: row, strings: strings, colors: colors, model: model)
                .equatable()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
          } header: {
            if let title = ChatListMeasureScreen.title(section.kind) { Text(title) }
          }
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
    }
  }

  /// One row; equal rows are not drawn again when the list changes
  /// elsewhere. Its menu is a view of its own, built only when shown.
  struct ChatListLine: View, Equatable {
    let row: ChatListRow
    let strings: ConduitStrings
    let colors: ArchivedRowColors
    let model: ChatListModel

    static let indent: CGFloat = 16

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.row == rhs.row && lhs.strings.localization == rhs.strings.localization
        && lhs.colors === rhs.colors && lhs.model === rhs.model
    }

    var body: some View {
      let id = row.id
      let model = model
      line.task(id: id) { await model.rowAppeared(id) }
    }

    @ViewBuilder
    private var line: some View {
      switch row {
      case .chat(let chat, let depth):
        Button {
        } label: {
          ArchivedChatRow(chat: chat, strings: strings, colors: colors)
            .padding(.leading, CGFloat(depth) * Self.indent)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ArchivedChatLine.spoken(chat, strings))
        .accessibilityAddTraits(.isButton)
        .contextMenu { ChatListInertMenu(strings: strings) }
      case .folder(let folder, let depth, let open):
        Button {
          model.toggleFolder(folder.id)
        } label: {
          HStack(spacing: 8) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
              .foregroundStyle(colors.secondary)
              .frame(width: 16)
            Text(folder.name)
              .lineLimit(1)
              .frame(maxWidth: .infinity, alignment: .leading)
            if folder.shared {
              Text("Shared")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(colors.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(colors.muted, in: RoundedRectangle(cornerRadius: 4))
            }
          }
          .foregroundStyle(colors.foreground)
          .padding(.leading, CGFloat(depth) * Self.indent)
          .padding(.vertical, 4)
        }
        .accessibilityAddTraits(open ? .isSelected : [])
      case .archived(let count):
        Button {
        } label: {
          HStack(spacing: 10) {
            Image(systemName: "archivebox")
            Text(strings.archived).frame(maxWidth: .infinity, alignment: .leading)
            Text("\(count)").foregroundStyle(colors.secondary)
          }
          .foregroundStyle(colors.foreground)
          .padding(.vertical, 4)
        }
      }
    }
  }

  /// Two items that do nothing, so the menu's cost is in the measurement.
  struct ChatListInertMenu: View {
    let strings: ConduitStrings

    var body: some View {
      Button {
      } label: {
        Label(strings.pin, systemImage: "pin")
      }
      Button {
      } label: {
        Label(strings.rename, systemImage: "pencil")
      }
    }
  }

  // MARK: UIKit

  private final class CollectionChatListController: UIViewController, UICollectionViewDelegate {
    private let model: ChatListModel
    private let applied: ViewApplySignpost
    private let palette = ConduitPalette.named(nil)
    private let strings = ConduitStrings(languageTag: nil)
    private var watching: Set<AnyCancellable> = []
    private var dataSource: UICollectionViewDiffableDataSource<ChatListSection.Kind, String>!
    private var collectionView: UICollectionView!
    private var shownKinds: [ChatListSection.Kind] = []
    private let status = UIActivityIndicatorView(style: .medium)
    private let retry = UIButton(configuration: .bordered())
    private let cannotReach = UILabel()

    private let relist = RelistControl()

    init(model: ChatListModel, applied: ViewApplySignpost) {
      self.model = model
      self.applied = applied
      super.init(nibName: nil, bundle: nil)
      navigationItem.rightBarButtonItem = relist.button(for: model)
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if isMovingFromParent {
        relist.stop()
        model.stopPaging()
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = palette.uiColor(.background)
      let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
        var list = UICollectionLayoutListConfiguration(appearance: .plain)
        list.showsSeparators = false
        list.backgroundColor = .clear
        let kind = self.flatMap { index < $0.shownKinds.count ? $0.shownKinds[index] : nil }
        list.headerMode = kind.flatMap(ChatListMeasureScreen.title) == nil ? .none : .supplementary
        return .list(using: list, layoutEnvironment: environment)
      }
      collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.backgroundColor = .clear
      collectionView.delegate = self
      view.addSubview(collectionView)

      let colors = ChatListCellColors(palette)
      let strings = strings
      let cell = UICollectionView.CellRegistration<ChatListCell, String> {
        [weak model] cell, _, id in
        guard let row = model?.row(id) else { return }
        cell.show(row, strings: strings, colors: colors)
      }
      let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionHeader
      ) { [weak self] header, _, indexPath in
        var content = UIListContentConfiguration.plainHeader()
        if let self, indexPath.section < self.shownKinds.count {
          content.text = ChatListMeasureScreen.title(self.shownKinds[indexPath.section])
        }
        header.contentConfiguration = content
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }
      dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
        collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
      }

      status.translatesAutoresizingMaskIntoConstraints = false
      retry.translatesAutoresizingMaskIntoConstraints = false
      retry.setTitle(strings.retry, for: .normal)
      retry.addAction(UIAction { [weak model] _ in model?.retry() }, for: .primaryActionTriggered)
      cannotReach.translatesAutoresizingMaskIntoConstraints = false
      cannotReach.text = ChatListMeasureScreen.cannotReach
      cannotReach.textColor = palette.uiColor(.textSecondaryTone)
      view.addSubview(status)
      view.addSubview(retry)
      view.addSubview(cannotReach)
      NSLayoutConstraint.activate([
        status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        status.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        retry.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        retry.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        cannotReach.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        cannotReach.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])

      // `$sections` tells the new rows before they are set, with the
      // model's rows by id already new.
      model.$sections
        .sink { [weak self] sections in self?.apply(sections) }
        .store(in: &watching)
      model.objectWillChange
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.showContent() }
        .store(in: &watching)
      showContent()
    }

    /// Timed as a view change too, as the SwiftUI screen's are.
    private func showContent() {
      applied.begin()
      let content = model.content
      collectionView.isHidden = content != .rows
      if content == .loading { status.startAnimating() } else { status.stopAnimating() }
      retry.isHidden = !(content == .unreachable(canRetry: true) || Self.failed(content))
      cannotReach.isHidden = content != .unreachable(canRetry: false)
    }

    private static func failed(_ content: ChatListModel.Content) -> Bool {
      if case .failed = content { return true }
      return false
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

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: true)
      guard let id = dataSource.itemIdentifier(for: indexPath),
        case .folder(let folder, _, _)? = model.row(id)
      else { return }
      model.toggleFolder(folder.id)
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

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard indexPaths.count == 1, let id = dataSource.itemIdentifier(for: indexPaths[0]),
        case .chat? = model.row(id)
      else { return nil }
      let strings = strings
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
        UIMenu(children: [
          UIAction(title: strings.pin, image: UIImage(systemName: "pin")) { _ in },
          UIAction(title: strings.rename, image: UIImage(systemName: "pencil")) { _ in },
        ])
      }
    }
  }

  /// The colours the cells draw with, made once per screen.
  private struct ChatListCellColors {
    let foreground: UIColor
    let secondary: UIColor
    let muted: UIColor
    let warning: UIColor

    init(_ palette: ConduitPalette) {
      foreground = palette.uiColor(.foreground)
      secondary = palette.uiColor(.textSecondaryTone)
      muted = palette.uiColor(.muted)
      warning = palette.uiColor(.statusWarning60)
    }
  }

  /// A row as a list cell: the same parts as the SwiftUI row, in UIKit
  /// content configurations and accessories.
  private final class ChatListCell: UICollectionViewListCell {
    private lazy var spinner = UIActivityIndicatorView(style: .medium)
    private lazy var hand = UIImageView(image: UIImage(systemName: "hand.raised.fill"))

    private static let dot = UIImage(systemName: "circle.fill")
    private static let titleFont = UIFont.preferredFont(forTextStyle: .body)
    private static let unreadTitleFont = UIFont.preferredFont(
      forTextStyle: .body
    ).withTraits(.traitBold)

    func show(_ row: ChatListRow, strings: ConduitStrings, colors: ChatListCellColors) {
      var content = UIListContentConfiguration.cell()
      content.textProperties.color = colors.foreground
      var accessories: [UICellAccessory] = []
      switch row {
      case .chat(let chat, let depth):
        indentationLevel = depth
        content.text = ArchivedChatRow.title(chat, strings)
        content.textProperties.numberOfLines = 2
        content.textProperties.font = chat.unread ? Self.unreadTitleFont : Self.titleFont
        content.image = Self.dot
        content.imageProperties.maximumSize = CGSize(width: 8, height: 8)
        content.imageProperties.tintColor = chat.unread ? colors.foreground : .clear
        if chat.onDevice {
          accessories.append(
            .label(text: strings.onDevice, options: .init(tintColor: colors.secondary)))
        }
        if chat.awaitingApproval {
          hand.tintColor = colors.warning
          accessories.append(
            .customView(configuration: .init(customView: hand, placement: .trailing())))
        } else if chat.answering {
          spinner.startAnimating()
          accessories.append(
            .customView(configuration: .init(customView: spinner, placement: .trailing())))
        }
        accessibilityLabel = ArchivedChatLine.spoken(chat, strings)
      case .folder(let folder, let depth, let open):
        indentationLevel = depth
        content.text = folder.name
        content.textProperties.numberOfLines = 1
        content.image = UIImage(systemName: open ? "chevron.down" : "chevron.right")
        content.imageProperties.tintColor = colors.secondary
        if folder.shared {
          accessories.append(.label(text: "Shared", options: .init(tintColor: colors.secondary)))
        }
        accessibilityLabel = folder.name
      case .archived(let count):
        indentationLevel = 0
        content.text = strings.archived
        content.image = UIImage(systemName: "archivebox")
        content.imageProperties.tintColor = colors.foreground
        accessories.append(.label(text: "\(count)", options: .init(tintColor: colors.secondary)))
        accessibilityLabel = strings.archived
      }
      contentConfiguration = content
      self.accessories = accessories
    }

    /// Clear on the screen's own background, with the list's highlight
    /// while pressed.
    override func updateConfiguration(using state: UICellConfigurationState) {
      var background = UIBackgroundConfiguration.listPlainCell().updated(for: state)
      if !state.isHighlighted, !state.isSelected { background.backgroundColor = .clear }
      backgroundConfiguration = background
    }
  }

  extension UIFont {
    fileprivate func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
      guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
      return UIFont(descriptor: descriptor, size: 0)
    }
  }
#endif
