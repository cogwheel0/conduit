// Debug and profile builds with native screens only: a placeholder that
// proves the way into a native screen and back to Flutter, follows the app's
// open chat (`OpenChatProbe`, debug builds only), and opens the measuring
// transcript (`TranscriptMeasureScreen`). Its English labels are debug text,
// not app strings, and chat titles are shown, never logged.
#if (DEBUG || CONDUIT_PROFILE) && CONDUIT_NATIVE_SCREENS
  import ConduitProtocol
  import ConduitScreens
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
      var openMeasure: () -> Void = {}
      let controller = UIHostingController(
        rootView: NativePlaceholderView(model: model, openChat: openChat, openMeasure: { openMeasure() })
      )
      openMeasure = { [weak controller] in
        guard let connection = model.connection else { return }
        #if DEBUG
          // The session has one subscription and the transcript takes it:
          // the probe stops following (its button can start it again).
          model.probe?.stopFollowing()
        #endif
        controller?.navigationController?.pushViewController(
          TranscriptMeasureScreen.make(
            client: connection, meter: ProtocolProbeBridge.meter,
            signposter: ProtocolProbeBridge.signposter),
          animated: true)
      }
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

  #if DEBUG
  /// One open-chat probe per client of the host: it outlives the screen, so
  /// it goes on following while Flutter's page sends, and writes each row to
  /// the debug log as `[open-chat-probe] …`.
  @MainActor
  private enum OpenChatProbes {
    private static var current: (connection: HostConnection, probe: OpenChatProbe)?

    static func probe(for connection: HostConnection?) -> OpenChatProbe? {
      guard let connection else { return nil }
      if let current, current.connection === connection { return current.probe }
      let probe = OpenChatProbe(client: connection) { NSLog("[open-chat-probe] %@", $0) }
      current = (connection, probe)
      return probe
    }
  }
  #endif

  @MainActor
  private final class NativePlaceholderModel: ObservableObject {
    let connection: HostConnection?
    #if DEBUG
      let probe: OpenChatProbe?
      @Published private(set) var probeRows: [OpenChatProbe.Row] = []
      @Published private(set) var probeFollowing = false
    #endif
    /// The process-wide frame and footprint log (`MeasureMonitor`), which
    /// keeps running after the screens close so it reads Flutter's page too.
    @Published private(set) var monitoring = MeasureMonitor.shared.isRunning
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
      #if DEBUG
        probe = OpenChatProbes.probe(for: connection)
        probeRows = probe?.rows ?? []
        probeFollowing = probe?.following ?? false
      #endif
      state = connection?.state ?? .idle
      observation = connection?.observe { [weak self] event in self?.take(event) }
      if state == .connected { Task { await self.load() } }
      #if DEBUG
        probe?.onChange = { [weak self] in
          guard let self, let probe = self.probe else { return }
          self.probeRows = probe.rows
          self.probeFollowing = probe.following
        }
      #endif
    }

    func setMonitoring(_ on: Bool) {
      if on { MeasureMonitor.shared.start() } else { MeasureMonitor.shared.stop() }
      monitoring = MeasureMonitor.shared.isRunning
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

    #if DEBUG
    func followOpenChat() async {
      await probe?.start()
      probeFollowing = probe?.following ?? false
    }

    /// A probe row as the screen lists it: the answer's id shortened.
    static func describe(_ row: OpenChatProbe.Row) -> String {
      var parts = [row.event]
      if let turn = row.turn { parts.append("…" + turn.suffix(8)) }
      if let length = row.textLength { parts.append("length \(length)") }
      if let blocks = row.blocks { parts.append("blocks \(blocks)") }
      if row.event.hasPrefix("chats.") || row.event == "route.remap", row.failure == nil {
        parts.append(row.chatId.map { "…" + $0.suffix(8) } ?? "new chat")
      }
      if let failure = row.failure { parts.append(failure) }
      return parts.joined(separator: " ")
    }
    #endif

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
    let openMeasure: () -> Void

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
          Button("Measure the open chat's transcript", action: openMeasure)
            .disabled(model.connection == nil)
          Toggle(
            "Log frames and footprint every second",
            isOn: Binding(get: { model.monitoring }, set: { model.setMonitoring($0) }))
          Button("Mark footprint") { MeasureMonitor.log(MeasureMonitor.footprintLine("mark")) }
        } header: {
          Text("Measuring")
        } footer: {
          Text("Each number goes to the device log as [chat-measure]. The log keeps running on Flutter's page.")
            .foregroundStyle(model.palette.color(.textSecondaryTone))
        }
        .listRowBackground(model.palette.color(.card))
        #if DEBUG
        Section {
          Button(
            model.probeFollowing ? "Following the app's open chat" : "Follow the app's open chat"
          ) {
            Task { await model.followOpenChat() }
          }
          .disabled(model.probe == nil || model.probeFollowing)
          Button("Clear") { model.probe?.clear() }
          ForEach(Array(model.probeRows.enumerated()), id: \.offset) { _, row in
            Text(NativePlaceholderModel.describe(row))
              .font(.caption.monospaced())
          }
        } header: {
          Text("Open chat probe")
        } footer: {
          Text(
            "Keeps following after you go back. Each row is also in the debug log as [open-chat-probe]."
          )
          .foregroundStyle(model.palette.color(.textSecondaryTone))
        }
        .listRowBackground(model.palette.color(.card))
        #endif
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
