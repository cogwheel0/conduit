// Debug builds with native screens only: a placeholder that proves the way
// into a native screen and back to Flutter. Its English labels are debug
// text, not app strings, and chat titles are shown, never logged.
#if DEBUG && CONDUIT_NATIVE_SCREENS
  import ConduitProtocol
  import ConduitStrings
  import ConduitTheme
  import SwiftUI
  import UIKit

  @MainActor
  enum NativePlaceholderScreen {
    /// Lists the chats through the app's client of the in-app host; a chat
    /// picked goes to `openChat` by its id.
    static func make(openChat: @escaping (String) -> Void) -> UIViewController {
      let model = NativePlaceholderModel(connection: ProtocolProbeBridge.shared.connection)
      let controller = UIHostingController(
        rootView: NativePlaceholderView(model: model, openChat: openChat)
      )
      // The app may be set to light or dark whatever the system is: the
      // screen and the bar above it follow the app.
      model.onAppearance = { [weak controller] style in
        controller?.overrideUserInterfaceStyle = style
        controller?.navigationController?.overrideUserInterfaceStyle = style
      }
      controller.navigationItem.title = "Native placeholder"
      controller.navigationItem.largeTitleDisplayMode = .never
      return controller
    }
  }

  @MainActor
  private final class NativePlaceholderModel: ObservableObject {
    let connection: HostConnection?
    @Published private(set) var state: HostConnectionState
    /// Nil until a list has loaded.
    @Published private(set) var chats: [ChatSummary]?
    @Published private(set) var failure: ErrorCode?
    /// Hermes is the only backend (the core's sidebar rule): the app shows
    /// no chat list, so a listed chat has nowhere to open (`handedBackChat`).
    @Published private(set) var hermesOnly = false
    /// The palette and the light or dark choice as the app's settings give
    /// them, or that they have not been read.
    @Published private(set) var settingsLabel = "not read"
    /// Told the app's own choice of light or dark (`.unspecified` to follow
    /// the system) each time the settings are read.
    var onAppearance: ((UIUserInterfaceStyle) -> Void)?
    @Published private(set) var palette = ConduitPalette.named(nil)
    @Published private(set) var strings = ConduitStrings(languageTag: nil)

    private var observation: HostConnectionObservation?
    private var loads = 0

    init(connection: HostConnection?) {
      self.connection = connection
      state = connection?.state ?? .idle
      observation = connection?.observe { [weak self] event in self?.take(event) }
      if state == .connected { Task { await self.load() } }
    }

    private func take(_ event: HostConnectionEvent) {
      guard let connection else { return }
      state = connection.state
      switch event {
      // A new session: whatever was shown is fetched again. Session-wide
      // events reach every session unasked.
      case .connected, .event(_, .success(.capabilitiesChanged)),
        .event(_, .success(.chatsChanged)):
        Task { await self.load() }
      default:
        break
      }
    }

    /// What the app offers, its palette and language, then the chats. Only
    /// the latest load is shown.
    func load() async {
      guard let connection else { return }
      loads += 1
      let load = loads
      if let capabilities = try? await connection.call(Methods.SystemCapabilities.self),
        load == loads
      {
        hermesOnly = capabilities.hermesOnly
      }
      if let app = try? await connection.call(Methods.SettingsGetApp.self), load == loads {
        palette = ConduitPalette.named(app.themePaletteId)
        settingsLabel = "\(app.themePaletteId), \(app.themeMode.rawValue)"
        switch app.themeMode {
        case .light: onAppearance?(.light)
        case .dark: onAppearance?(.dark)
        default: onAppearance?(.unspecified)
        }
        strings = ConduitStrings(languageTag: app.localeCode)
      }
      do {
        let list = try await connection.call(Methods.ChatsList.self)
        guard load == loads else { return }
        chats = list.chats
        failure = nil
      } catch {
        guard load == loads else { return }
        failure = (error as? RpcError)?.code ?? .internal
      }
    }

    var stateLabel: String {
      guard connection != nil else { return "No client: the protocol probe is not attached" }
      switch state {
      case .idle: return "Not started"
      case .waiting: return "Waiting for the host (CONDUIT_NATIVE_SCREENS=true?)"
      case .opening: return "Opening"
      case .connected: return "Connected"
      case .disconnected(let reason): return "Disconnected: \(Self.name(reason))"
      case .incompatible(let hostVersion): return "Incompatible host \(hostVersion)"
      }
    }

    var canReconnect: Bool {
      switch state {
      case .disconnected(.refused), .disconnected(.handshakeFailed): return true
      default: return false
      }
    }

    private static func name(_ reason: HostDisconnect) -> String {
      switch reason {
      case .refused(let refusal): return "open refused (\(refusal.rawValue))"
      case .handshakeFailed(let code): return "handshake failed (\(name(code)))"
      case .closedByHost: return "closed by the host"
      case .sendFailed: return "a send failed"
      case .restarted: return "the Dart side restarted"
      }
    }

    /// The code as the core names it; one this build does not know came
    /// from elsewhere and is not shown.
    static func name(_ code: ErrorCode) -> String {
      if case .other = code { return "other" }
      return code.rawValue
    }
  }

  private struct NativePlaceholderView: View {
    @ObservedObject var model: NativePlaceholderModel
    let openChat: (String) -> Void

    var body: some View {
      List {
        Section("Connection") {
          LabeledContent("Host", value: model.stateLabel)
          LabeledContent("Settings", value: model.settingsLabel)
          if model.canReconnect {
            Button("Reconnect") { model.connection?.reconnect() }
          }
        }
        .listRowBackground(model.palette.color(.card))
        Section {
          chatRows
        } header: {
          Text("Chats")
        } footer: {
          if model.hermesOnly {
            Text("Hermes-only: the app shows no chat list, so these do not open in it.")
              .foregroundStyle(model.palette.color(.textSecondaryTone))
          }
        }
        .listRowBackground(model.palette.color(.card))
      }
      .scrollContentBackground(.hidden)
      .background(model.palette.color(.background))
      .foregroundStyle(model.palette.color(.foreground))
      .tint(model.palette.color(.primary))
      .refreshable { await model.load() }
    }

    @ViewBuilder
    private var chatRows: some View {
      if let failure = model.failure {
        Text("\(model.strings.failedToLoadChats) (\(NativePlaceholderModel.name(failure)))")
          .foregroundStyle(model.palette.color(.statusError60))
        Button(model.strings.retry) { Task { await model.load() } }
      } else if let chats = model.chats {
        if chats.isEmpty {
          Text(model.strings.noResults)
            .foregroundStyle(model.palette.color(.textSecondaryTone))
        }
        ForEach(Array(chats.enumerated()), id: \.offset) { _, chat in
          Button(chat.title.isEmpty ? "Untitled" : chat.title) { openChat(chat.id) }
            .disabled(model.hermesOnly)
            .foregroundStyle(
              model.hermesOnly
                ? model.palette.color(.textSecondaryTone) : model.palette.color(.foreground))
        }
      } else {
        ProgressView()
      }
    }
  }
#endif
