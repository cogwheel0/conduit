#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import SwiftUI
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
      let controller = UIHostingController(rootView: ArchivedChatsView(model: model))
      controller.navigationItem.title = model.strings.archived
      controller.navigationItem.largeTitleDisplayMode = .never
      model.onExit = handBack
      // The app may be set to light or dark whatever the system is, and to
      // a language of its own: the screen and its bar follow the app.
      model.onAppearance = { [weak controller, weak model] appearance in
        let style: UIUserInterfaceStyle =
          switch appearance.style {
          case .light: .light
          case .dark: .dark
          case .system: .unspecified
          }
        controller?.overrideUserInterfaceStyle = style
        controller?.navigationController?.overrideUserInterfaceStyle = style
        if let model { controller?.navigationItem.title = model.strings.archived }
      }
      return controller
    }
  }

  struct ArchivedChatsView: View {
    @ObservedObject var model: ArchivedChatsModel
    @StateObject private var prompts = ArchivedChatPrompts()

    private var strings: ConduitStrings { model.strings }
    private var palette: ConduitPalette { model.palette }

    var body: some View {
      content
        .background(palette.color(.background).ignoresSafeArea())
        .foregroundStyle(palette.color(.foreground))
        .tint(palette.color(.primary))
        .environment(\.layoutDirection, strings.rightToLeft ? .rightToLeft : .leftToRight)
        .alert(
          strings.deleteChatTitle,
          isPresented: shown($prompts.deleting),
          presenting: prompts.deleting
        ) { id in
          Button(strings.delete, role: .destructive) {
            Task { await model.delete(id) }
          }
          Button(strings.cancel, role: .cancel) {}
        } message: { _ in
          Text(strings.deleteChatMessage)
        }
        .alert(
          strings.renameChat, isPresented: shown($prompts.renaming), presenting: prompts.renaming
        ) { id in
          TextField(strings.enterChatName, text: $prompts.newTitle)
          Button(strings.save) { Task { await model.rename(id, to: prompts.newTitle) } }
            .disabled(prompts.newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          Button(strings.cancel, role: .cancel) {}
        }
        .alert(
          strings.newFolder, isPresented: shown($prompts.foldering), presenting: prompts.foldering
        ) { id in
          TextField(strings.folderName, text: $prompts.folderName)
          Button(strings.create) {
            Task { await model.moveToNewFolder(id, named: prompts.folderName) }
          }
          .disabled(prompts.folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          Button(strings.cancel, role: .cancel) {}
        }
        .alert(
          failureMessage ?? "",
          isPresented: Binding(
            get: { model.failure != nil },
            set: { if !$0 { model.failure = nil } }
          )
        ) {
          Button(strings.ok, role: .cancel) {}
        }
    }

    @ViewBuilder
    private var content: some View {
      switch model.content {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .failed, .unreachable(canRetry: true):
        notice(strings.failedToLoadChats, retry: true)
      case .unreachable(canRetry: false):
        notice(strings.failedToLoadChats, retry: false)
      case .empty:
        // Pull to refresh still works on the empty list.
        List {}
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
          .overlay { empty }
          .refreshable { await model.refresh() }
      case .rows:
        rows
      }
    }

    private var empty: some View {
      VStack(spacing: 12) {
        Image(systemName: "archivebox")
          .font(.largeTitle)
          .accessibilityHidden(true)
        Text(strings.archivedChatsEmpty)
          .font(.body)
          .multilineTextAlignment(.center)
      }
      .foregroundStyle(palette.color(.textSecondaryTone))
      .padding()
    }

    private func notice(_ text: String, retry: Bool) -> some View {
      VStack(spacing: 16) {
        Text(text)
          .multilineTextAlignment(.center)
          .foregroundStyle(palette.color(.textSecondaryTone))
        if retry {
          Button(strings.retry) { Task { await model.retry() } }
            .buttonStyle(.bordered)
        }
      }
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var rows: some View {
      let colors = ArchivedRowColors.of(palette)
      let canOpen = model.canOpen
      let folders = model.folders
      return List {
        ForEach(model.chats ?? [], id: \.id) { chat in
          ArchivedChatLine(
            chat: chat,
            canOpen: canOpen,
            folders: folders,
            strings: strings,
            colors: colors,
            model: model,
            prompts: prompts
          )
          .equatable()
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        }
        if model.loadingMore {
          ProgressView()
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
      }
      // Flat, as the app's own chat lists are: no card and no separators.
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .refreshable { await model.refresh() }
    }

    private var failureMessage: String? {
      switch model.failure {
      case .unarchive: strings.failedToUpdateArchive
      case .pin: strings.failedToUpdatePin
      case .delete: strings.failedToDeleteChat
      case .rename: strings.failedToRenameChat
      case .markUnread: strings.failedToMarkChatUnread
      case .duplicate: strings.libreChatCopyFailed
      case .move: strings.failedToMoveChat
      case .createFolder: strings.failedToCreateFolder
      case .generateTitle: strings.generateTitleFailed
      case .generateTitleNone: strings.generateTitleNone
      case .refresh: strings.failedToLoadChats
      case nil: nil
      }
    }

    private func shown<T>(_ item: Binding<T?>) -> Binding<Bool> {
      Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
  }

  /// The chat a row asked to delete, rename or move into a new folder, by
  /// id: the list presents each prompt once rather than every row holding
  /// its own.
  @MainActor
  final class ArchivedChatPrompts: ObservableObject {
    @Published var deleting: String?
    @Published var renaming: String?
    @Published var newTitle = ""
    @Published var foldering: String?
    @Published var folderName = ""

    func delete(_ id: String) { deleting = id }

    func rename(_ chat: ChatSummary) {
      newTitle = chat.title
      renaming = chat.id
    }

    func moveToNewFolder(_ id: String) {
      folderName = ""
      foldering = id
    }
  }

  /// The colours a row draws with, made once per palette: a fresh dynamic
  /// colour per row would be one more object per row, and never equal to
  /// the last, so every row would redraw.
  @MainActor
  final class ArchivedRowColors {
    let id: ConduitPaletteID
    let foreground: Color
    let secondary: Color
    let muted: Color
    let warning: Color
    let primary: Color
    let destructive: Color

    private init(_ palette: ConduitPalette) {
      id = palette.id
      foreground = palette.color(.foreground)
      secondary = palette.color(.textSecondaryTone)
      muted = palette.color(.muted)
      warning = palette.color(.statusWarning60)
      primary = palette.color(.primary)
      destructive = palette.color(.destructive)
    }

    private static var last: ArchivedRowColors?

    static func of(_ palette: ConduitPalette) -> ArchivedRowColors {
      if let last, last.id == palette.id { return last }
      let made = ArchivedRowColors(palette)
      last = made
      return made
    }
  }

  /// One row with what it offers. It holds what it draws and ids to act on;
  /// its menu and swipes are views of their own, built only when shown, so
  /// a row the list has drawn keeps little of them. Equal rows are not
  /// drawn again when the list changes elsewhere.
  struct ArchivedChatLine: View, Equatable {
    let chat: ChatSummary
    let canOpen: Bool
    let folders: [FolderSummary]
    let strings: ConduitStrings
    let colors: ArchivedRowColors
    let model: ArchivedChatsModel
    let prompts: ArchivedChatPrompts

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.chat == rhs.chat && lhs.canOpen == rhs.canOpen && lhs.folders == rhs.folders
        && lhs.strings.localization == rhs.strings.localization && lhs.colors === rhs.colors
        && lhs.model === rhs.model && lhs.prompts === rhs.prompts
    }

    var body: some View {
      let id = chat.id
      let model = model
      let prompts = prompts
      let line = Button {
        model.open(id)
      } label: {
        ArchivedChatRow(chat: chat, strings: strings, colors: colors)
      }
      .disabled(!canOpen)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Self.spoken(chat, strings))
      .accessibilityAddTraits(.isButton)
      .task(id: id) { await model.rowAppeared(id) }
      if chat.readOnly {
        // Another user's chat: the server refuses every change to it.
        line
      } else {
        line
          .swipeActions(edge: .leading, allowsFullSwipe: true) {
            ArchivedChatSwipe(
              action: .unarchive, id: id, strings: strings, colors: colors, model: model,
              prompts: prompts)
          }
          .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            ArchivedChatSwipe(
              action: .delete, id: id, strings: strings, colors: colors, model: model,
              prompts: prompts)
          }
          .contextMenu {
            ArchivedChatMenu(
              chat: chat, folders: folders, strings: strings, model: model, prompts: prompts)
          }
          .accessibilityAction(named: strings.unarchive) {
            Task { await model.unarchive(id) }
          }
          .accessibilityAction(named: strings.delete) { prompts.delete(id) }
      }
    }

    /// The title, then the states the row shows, as one phrase.
    static func spoken(_ chat: ChatSummary, _ strings: ConduitStrings) -> String {
      var parts = [ArchivedChatRow.title(chat, strings)]
      if chat.unread { parts.append(strings.chatUnreadState) }
      if chat.awaitingApproval {
        parts.append(strings.chatWaitingForApproval)
      } else if chat.answering {
        parts.append(strings.chatComparisonSlotResponding)
      }
      if chat.onDevice { parts.append(strings.onDevice) }
      return parts.joined(separator: ", ")
    }
  }

  /// A row's swipe: Unarchive from the leading edge, Delete from the trailing.
  struct ArchivedChatSwipe: View {
    enum Action { case unarchive, delete }

    let action: Action
    let id: String
    let strings: ConduitStrings
    let colors: ArchivedRowColors
    let model: ArchivedChatsModel
    let prompts: ArchivedChatPrompts

    var body: some View {
      switch action {
      case .unarchive:
        Button {
          Task { await model.unarchive(id) }
        } label: {
          Label(strings.unarchive, systemImage: "archivebox")
        }
        .tint(colors.primary)
      case .delete:
        Button {
          prompts.delete(id)
        } label: {
          Label(strings.delete, systemImage: "trash")
        }
        .tint(colors.destructive)
      }
    }
  }

  /// The sidebar's menu for a chat, in its order.
  struct ArchivedChatMenu: View {
    let chat: ChatSummary
    let folders: [FolderSummary]
    let strings: ConduitStrings
    let model: ArchivedChatsModel
    let prompts: ArchivedChatPrompts

    var body: some View {
      let id = chat.id
      Button {
        Task { await model.unarchive(id) }
      } label: {
        Label(strings.unarchive, systemImage: "archivebox")
      }
      Button {
        Task { await model.pin(id) }
      } label: {
        Label(strings.pin, systemImage: "pin")
      }
      if chat.menu.share {
        Button {
          model.share(id)
        } label: {
          Label(strings.shareChat, systemImage: "square.and.arrow.up")
        }
      }
      Button {
        prompts.rename(chat)
      } label: {
        Label(strings.rename, systemImage: "pencil")
      }
      if chat.menu.generateTitle {
        Button {
          Task { await model.generateTitle(id) }
        } label: {
          Label(strings.generateTitle, systemImage: "sparkles")
        }
      }
      // As the sidebar offers it: on a chat already read.
      if chat.menu.markUnread && !chat.unread {
        Button {
          Task { await model.markUnread(id) }
        } label: {
          Label(strings.markAsUnread, systemImage: "message.badge")
        }
      }
      if chat.menu.duplicate {
        Button {
          Task { await model.duplicate(id) }
        } label: {
          Label(strings.libreChatDuplicateChat, systemImage: "plus.square.on.square")
        }
      }
      if chat.menu.move {
        Menu {
          Button {
            prompts.moveToNewFolder(id)
          } label: {
            Label(strings.newFolder, systemImage: "folder.badge.plus")
          }
          if chat.folderId != nil {
            Button {
              Task { await model.move(id, to: nil) }
            } label: {
              Label(strings.noFolder, systemImage: "folder.badge.minus")
            }
          }
          ForEach(ArchivedChatsModel.moveTargets(for: chat, in: folders), id: \.id) { target in
            Button {
              Task { await model.move(id, to: target.id) }
            } label: {
              Label(target.path.joined(separator: " › "), systemImage: "folder")
            }
          }
        } label: {
          Label(strings.move, systemImage: "folder")
        }
      }
      Button(role: .destructive) {
        prompts.delete(id)
      } label: {
        Label(strings.delete, systemImage: "trash")
      }
    }
  }

  /// One archived chat: an unread dot, its title, an "On device" badge, and
  /// at the trailing edge a raised hand while it waits for an approval or a
  /// spinner while it answers.
  struct ArchivedChatRow: View {
    let chat: ChatSummary
    let strings: ConduitStrings
    let colors: ArchivedRowColors

    @ScaledMetric(relativeTo: .body) private var dot: CGFloat = 8

    static func title(_ chat: ChatSummary, _ strings: ConduitStrings) -> String {
      chat.title.isEmpty ? strings.untitled : chat.title
    }

    var body: some View {
      HStack(spacing: 10) {
        Circle()
          .fill(colors.foreground)
          .frame(width: dot, height: dot)
          .opacity(chat.unread ? 1 : 0)
        Text(Self.title(chat, strings))
          .font(chat.unread ? .body.weight(.semibold) : .body)
          .foregroundStyle(colors.foreground)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
        if chat.onDevice {
          Text(strings.onDevice)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(colors.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(colors.muted, in: RoundedRectangle(cornerRadius: 4))
        }
        if chat.awaitingApproval {
          Image(systemName: "hand.raised.fill")
            .foregroundStyle(colors.warning)
        } else if chat.answering {
          ProgressView()
        }
      }
      .padding(.vertical, 4)
    }
  }
#endif
