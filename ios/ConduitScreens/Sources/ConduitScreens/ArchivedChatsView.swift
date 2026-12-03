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
    @State private var deleting: ChatSummary?
    @State private var renaming: ChatSummary?
    @State private var newTitle = ""
    @State private var foldering: ChatSummary?
    @State private var folderName = ""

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
          isPresented: shown($deleting),
          presenting: deleting
        ) { chat in
          Button(strings.delete, role: .destructive) {
            Task { await model.delete(chat.id) }
          }
          Button(strings.cancel, role: .cancel) {}
        } message: { _ in
          Text(strings.deleteChatMessage)
        }
        .alert(strings.renameChat, isPresented: shown($renaming), presenting: renaming) { chat in
          TextField(strings.enterChatName, text: $newTitle)
          Button(strings.save) { Task { await model.rename(chat.id, to: newTitle) } }
            .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          Button(strings.cancel, role: .cancel) {}
        }
        .alert(strings.newFolder, isPresented: shown($foldering), presenting: foldering) { chat in
          TextField(strings.folderName, text: $folderName)
          Button(strings.create) {
            Task { await model.moveToNewFolder(chat.id, named: folderName) }
          }
          .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
      List {
        ForEach(model.chats ?? [], id: \.id) { chat in
          row(chat)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .task(id: chat.id) { await model.rowAppeared(chat.id) }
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

    @ViewBuilder
    private func row(_ chat: ChatSummary) -> some View {
      let line = Button {
        model.open(chat.id)
      } label: {
        ArchivedChatRow(chat: chat, strings: strings, palette: palette)
      }
      .disabled(!model.canOpen)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(spoken(chat))
      .accessibilityAddTraits(.isButton)
      if chat.readOnly {
        // Another user's chat: the server refuses every change to it.
        line
      } else {
        line
          .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
              Task { await model.unarchive(chat.id) }
            } label: {
              Label(strings.unarchive, systemImage: "archivebox")
            }
            .tint(palette.color(.primary))
          }
          .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
              deleting = chat
            } label: {
              Label(strings.delete, systemImage: "trash")
            }
            .tint(palette.color(.destructive))
          }
          .contextMenu { menu(chat) }
          .accessibilityAction(named: strings.unarchive) {
            Task { await model.unarchive(chat.id) }
          }
          .accessibilityAction(named: strings.delete) { deleting = chat }
      }
    }

    /// The sidebar's menu for a chat, in its order.
    @ViewBuilder
    private func menu(_ chat: ChatSummary) -> some View {
      Button {
        Task { await model.unarchive(chat.id) }
      } label: {
        Label(strings.unarchive, systemImage: "archivebox")
      }
      Button {
        Task { await model.pin(chat.id) }
      } label: {
        Label(strings.pin, systemImage: "pin")
      }
      if chat.menu.share {
        Button {
          model.share(chat.id)
        } label: {
          Label(strings.shareChat, systemImage: "square.and.arrow.up")
        }
      }
      Button {
        newTitle = chat.title
        renaming = chat
      } label: {
        Label(strings.rename, systemImage: "pencil")
      }
      if chat.menu.generateTitle {
        Button {
          Task { await model.generateTitle(chat.id) }
        } label: {
          Label(strings.generateTitle, systemImage: "sparkles")
        }
      }
      // As the sidebar offers it: on a chat already read.
      if chat.menu.markUnread && !chat.unread {
        Button {
          Task { await model.markUnread(chat.id) }
        } label: {
          Label(strings.markAsUnread, systemImage: "message.badge")
        }
      }
      if chat.menu.duplicate {
        Button {
          Task { await model.duplicate(chat.id) }
        } label: {
          Label(strings.libreChatDuplicateChat, systemImage: "plus.square.on.square")
        }
      }
      if chat.menu.move {
        Menu {
          Button {
            folderName = ""
            foldering = chat
          } label: {
            Label(strings.newFolder, systemImage: "folder.badge.plus")
          }
          if chat.folderId != nil {
            Button {
              Task { await model.move(chat.id, to: nil) }
            } label: {
              Label(strings.noFolder, systemImage: "folder.badge.minus")
            }
          }
          ForEach(model.moveTargets(for: chat), id: \.id) { target in
            Button {
              Task { await model.move(chat.id, to: target.id) }
            } label: {
              Label(target.path.joined(separator: " › "), systemImage: "folder")
            }
          }
        } label: {
          Label(strings.move, systemImage: "folder")
        }
      }
      Button(role: .destructive) {
        deleting = chat
      } label: {
        Label(strings.delete, systemImage: "trash")
      }
    }

    /// The title, then the states the row shows, as one phrase.
    private func spoken(_ chat: ChatSummary) -> String {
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

  /// One archived chat: an unread dot, its title, an "On device" badge, and
  /// at the trailing edge a raised hand while it waits for an approval or a
  /// spinner while it answers.
  struct ArchivedChatRow: View {
    let chat: ChatSummary
    let strings: ConduitStrings
    let palette: ConduitPalette

    @ScaledMetric(relativeTo: .body) private var dot: CGFloat = 8

    static func title(_ chat: ChatSummary, _ strings: ConduitStrings) -> String {
      chat.title.isEmpty ? strings.untitled : chat.title
    }

    var body: some View {
      HStack(spacing: 10) {
        Circle()
          .fill(palette.color(.foreground))
          .frame(width: dot, height: dot)
          .opacity(chat.unread ? 1 : 0)
        Text(Self.title(chat, strings))
          .font(chat.unread ? .body.weight(.semibold) : .body)
          .foregroundStyle(palette.color(.foreground))
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
        if chat.onDevice {
          Text(strings.onDevice)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(palette.color(.textSecondaryTone))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.color(.muted), in: RoundedRectangle(cornerRadius: 4))
        }
        if chat.awaitingApproval {
          Image(systemName: "hand.raised.fill")
            .foregroundStyle(palette.color(.statusWarning60))
        } else if chat.answering {
          ProgressView()
        }
      }
      .padding(.vertical, 4)
    }
  }
#endif
