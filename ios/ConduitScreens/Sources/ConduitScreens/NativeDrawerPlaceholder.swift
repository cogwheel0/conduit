#if os(iOS)
  import ConduitProtocol
  import SwiftUI
  import UIKit

  /// What the native drawer shows until the chat list is built: a way to
  /// close it and one button per hand-off. The app offers it in debug and
  /// profile builds only, so its English labels are debug text, not app
  /// strings.
  @MainActor
  public enum NativeDrawerPlaceholder {
    /// The first few chats come from `client`; `useFlutterDrawer` makes the
    /// phone's sidebar Flutter's again.
    public static func make(
      client: ScreenHostClient?,
      drawer: NativeDrawerController,
      useFlutterDrawer: @escaping () -> Void
    ) -> UIViewController {
      let model = NativeDrawerPlaceholderModel(client: client)
      model.perform = { [weak drawer] request in await drawer?.perform(request) ?? .failed }
      model.close = { [weak drawer] in drawer?.close() }
      model.useFlutterDrawer = { [weak drawer] in
        useFlutterDrawer()
        drawer?.close()
      }
      return UIHostingController(rootView: NativeDrawerPlaceholderView(model: model))
    }
  }

  @MainActor
  final class NativeDrawerPlaceholderModel: ObservableObject {
    @Published private(set) var chats: [ChatSummary] = []
    @Published private(set) var answer: String?
    var perform: ((DrawerHandOff) async -> DrawerHandOffOutcome)?
    var close: (() -> Void)?
    var useFlutterDrawer: (() -> Void)?

    private let client: ScreenHostClient?
    private var watching: AnyObject?

    init(client: ScreenHostClient?) {
      self.client = client
      watching = client?.watch { [weak self] event in
        if case .connected = event { Task { await self?.load() } }
      }
      if client?.state == .connected { Task { await self.load() } }
    }

    func load() async {
      guard let client, let list = try? await client.call(Methods.ChatsList.self) else { return }
      chats = Array(list.chats.prefix(3))
    }

    func run(_ request: DrawerHandOff, _ label: String) {
      answer = "\(label): waiting"
      Task {
        let outcome = await perform?(request) ?? .failed
        answer = "\(label): \(outcome)"
      }
    }
  }

  private struct NativeDrawerPlaceholderView: View {
    @ObservedObject var model: NativeDrawerPlaceholderModel

    var body: some View {
      NavigationStack {
        List {
          Section("Hand-offs") {
            ForEach(model.chats, id: \.id) { chat in
              let title = chat.title.isEmpty ? "Untitled" : chat.title
              Button("Open \(title)") { model.run(.openChat(chat.id), "Open chat") }
            }
            Button("Open a chat that is not here") {
              model.run(.openChat("not-a-chat"), "Open missing chat")
            }
            Button("New chat") { model.run(.newChat, "New chat") }
            Button("Open Settings") { model.run(.openSettings, "Settings") }
            Button("Open a folder") { model.run(.openFolder("not-a-folder"), "Folder") }
            Button("Open Notes") { model.run(.openDestination("notes"), "Notes") }
          }
          if let answer = model.answer {
            Section("Last answer") { Text(answer) }
          }
          Section {
            Button("Use Flutter's drawer") { model.useFlutterDrawer?() }
          }
        }
        .navigationTitle("Native drawer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") { model.close?() }
          }
        }
      }
    }
  }
#endif
