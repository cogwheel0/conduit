#if DEBUG
import ConduitProtocol
import Flutter
import UIKit

/// Debug builds only: a probe of the in-app protocol host, which a build with
/// `--dart-define=CONDUIT_PROTOCOL_HOST=true` starts on the Dart side
/// (`lib/platform/protocol_channel_host.dart`). No UI.
///
/// Once a window of the app is in front, it starts a `HostConnection`. For
/// each start of the Dart side it logs `[protocol-probe] open` as the first
/// session opens, then lists the chats and logs `[protocol-probe] ok N chats`,
/// or `[protocol-probe] failed <reason>`: again after a restart, not for a
/// second `ready` of the same start or a session the connection replaces. It
/// logs counts and error codes only, never a title, an id, an address or any
/// other content. Without the define the Dart side never answers, and the
/// probe logs nothing. The session stays open afterwards.
///
/// A CarPlay-only launch has no window in front, so it never opens a
/// session, and the host is never built.
@MainActor
final class ProtocolProbeBridge: ConduitBridge {
  static let shared = ProtocolProbeBridge()

  private weak var host: ConduitBridgeHost?
  /// The app's one client of the host: a channel takes one handler, so
  /// native screens observe this connection rather than start their own.
  private(set) var connection: HostConnection?
  /// The starts of the Dart side the probe last said it opens for, and
  /// listed the chats of.
  private var reported: String?
  private var listed: String?
  private var activation: NSObjectProtocol?

  func attach(to host: ConduitBridgeHost) {
    self.host = host
    connection?.stop()
    reported = nil
    listed = nil
    let connection = HostConnection(
      control: FlutterHostChannel<JSONValue>.control(host.messenger),
      rpc: FlutterHostChannel<String>.rpc(host.messenger),
      identity: .init(
        clientName: "protocol-probe",
        clientVersion: "1",
        locale: Locale.current.identifier
      )
    )
    connection.onEvent = { [weak self, weak connection] event in
      guard let self, let connection else { return }
      self.handle(event, on: connection)
    }
    self.connection = connection
    whenWindowInFront { connection.start() }
  }

  private func handle(_ event: HostConnectionEvent, on connection: HostConnection) {
    let start = connection.hostStart
    switch event {
    case .opening:
      guard start != reported else { return }
      reported = start
      log("open")
    case .connected:
      guard start != listed else { return }
      listed = start
      Task { @MainActor in
        let outcome: String
        do {
          let list = try await connection.call(Methods.ChatsList.self)
          outcome = "ok \(list.chats.count) chats"
        } catch {
          let code = (error as? RpcError)?.code
          outcome = code == .daemonUnavailable ? "failed session gone" : "failed \(Self.name(code))"
        }
        // A later attach stopped this connection, or the Dart side started
        // again under it: this call's result is not the new probe's.
        guard self.connection === connection, connection.hostStart == start else { return }
        self.log(outcome)
      }
    case .disconnected(.refused(let refusal)):
      log("failed open \(refusal.rawValue)")
    case .disconnected(.handshakeFailed(let code)):
      log("failed \(Self.name(code))")
    case .incompatible:
      guard start != reported else { return }
      reported = start
      log("failed version")
    case .disconnected, .event:
      break
    }
  }

  /// The code as the core names it, or `other` for one this build does not
  /// know: an unknown code came from elsewhere and is not logged.
  private static func name(_ code: ErrorCode?) -> String {
    switch code {
    case nil, .other?: return "other"
    case let code?: return code.rawValue
    }
  }

  private func whenWindowInFront(_ run: @escaping () -> Void) {
    if let activation { NotificationCenter.default.removeObserver(activation) }
    activation = nil
    if host?.activeWindowScene != nil {
      run()
      return
    }
    activation = NotificationCenter.default.addObserver(
      forName: UIScene.didActivateNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      MainActor.assumeIsolated {
        guard let self, note.object is UIWindowScene else { return }
        if let activation = self.activation {
          NotificationCenter.default.removeObserver(activation)
        }
        self.activation = nil
        run()
      }
    }
  }

  private func log(_ line: String) {
    NSLog("[protocol-probe] %@", line)
  }
}
#endif
