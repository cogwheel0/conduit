#if CONDUIT_NATIVE_SCREENS
import ConduitProtocol
import Flutter
import UIKit
import os

/// The app's one client of the in-app protocol host, which a build with
/// `--dart-define=CONDUIT_NATIVE_SCREENS=true` starts on the Dart side
/// (`lib/platform/protocol_channel_host.dart`). No UI.
///
/// A channel takes one handler, so native screens observe this connection
/// rather than start their own. It starts when the first native screen
/// opens (`NativeScreenBridge`), not at launch: a build whose screens all
/// stay Flutter's never builds the host, and neither does a CarPlay-only
/// launch, which has no window to open a screen in.
///
/// In a debug build it also probes the host: for each start of the Dart side
/// it logs `[protocol-probe] open` as the first session opens, then lists the
/// chats and logs `[protocol-probe] ok N chats`, or `[protocol-probe] failed
/// <reason>`: again after a restart, not for a second `ready` of the same
/// start or a session the connection replaces. Then it asks the byte routes
/// for a path none serves and logs `[protocol-probe] bytes ok 404` (the
/// frames went both ways) or `[protocol-probe] bytes failed <reason>`. It
/// logs counts, statuses and error codes only, never a title, an id, an
/// address or any other content.
@MainActor
final class ProtocolProbeBridge: ConduitBridge {
  static let shared = ProtocolProbeBridge()

  /// Stopped and replaced on each attach; started by the first screen.
  private(set) var connection: HostConnection?

  /// Debug and profile builds only: the intervals the chat list's measuring
  /// screens are read by in Instruments (os_signpost, subsystem
  /// `app.cogwheel.conduit`, category `native-screens`). A release build
  /// records none.
  static let signposter: OSSignposter = {
    #if DEBUG || CONDUIT_PROFILE
      OSSignposter(subsystem: "app.cogwheel.conduit", category: "native-screens")
    #else
      .disabled
    #endif
  }()
  /// Frames that carry only what is new: asked for in debug and profile
  /// builds, where the open-chat probe (`OpenChatProbe`) and the measuring
  /// transcript (`TranscriptMeasureScreen`) read them. The launch argument
  /// `-ConduitMeasureWholeFrames YES` asks for whole frames instead, to
  /// measure the traffic without them.
  #if DEBUG || CONDUIT_PROFILE
    private static var features: [String]? {
      UserDefaults.standard.bool(forKey: "ConduitMeasureWholeFrames") ? nil : [TurnFrames.feature]
    }
  #else
    private static let features: [String]? = nil
  #endif

  /// Debug and profile builds only: what each session receives, for the
  /// measuring transcript. A release build counts nothing.
  #if DEBUG || CONDUIT_PROFILE
    static let meter: WireMeter? = WireMeter()
  #else
    static let meter: WireMeter? = nil
  #endif

  #if DEBUG
    /// The starts of the Dart side the probe last said it opens for, and
    /// listed the chats of.
    private var reported: String?
    private var listed: String?
  #endif

  func attach(to host: ConduitBridgeHost) {
    connection?.stop()
    let connection = HostConnection(
      control: FlutterHostChannel<JSONValue>.control(host.messenger),
      rpc: FlutterHostChannel<String>.rpc(host.messenger),
      bytes: FlutterHostChannel<Data>.bytes(host.messenger),
      identity: .init(
        clientName: "protocol-probe",
        clientVersion: "1",
        locale: Locale.current.identifier,
        features: Self.features
      ),
      signposter: Self.signposter,
      meter: Self.meter
    )
    #if DEBUG
      reported = nil
      listed = nil
      connection.onEvent = { [weak self, weak connection] event in
        guard let self, let connection else { return }
        self.handle(event, on: connection)
      }
    #endif
    self.connection = connection
  }

  #if DEBUG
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
          let bytes: String
          do {
            _ = try await connection.fetch("/protocol-probe", query: [:], limit: 1024)
            bytes = "bytes failed answered"
          } catch let error as RpcError where error.args["status"] == "404" {
            bytes = "bytes ok 404"
          } catch {
            bytes = "bytes failed \(Self.name((error as? RpcError)?.code))"
          }
          guard self.connection === connection, connection.hostStart == start else { return }
          self.log(bytes)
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

    private func log(_ line: String) {
      NSLog("[protocol-probe] %@", line)
    }
  #endif
}
#endif
