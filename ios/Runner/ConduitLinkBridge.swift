import Flutter
import Foundation

/// Hands Dart the `conduit://` links iOS opens the app with. Dart reads and
/// checks them (`parseConduitLink`); nothing here acts on one.
final class ConduitLinkBridge: ConduitBridge {
  static let shared = ConduitLinkBridge()

  private var channel: FlutterMethodChannel?

  /// Kept until Dart asks, as a link can be what starts the app. The last one
  /// opened counts.
  private var waiting: String?

  /// The scheme this build registers: `conduit`, and `conduit-debug` where it
  /// can stand beside the release.
  private let scheme =
    (Bundle.main.object(forInfoDictionaryKey: "AppUrlScheme") as? String)?.lowercased()
    ?? "conduit"

  private init() {}

  func attach(to host: ConduitBridgeHost) {
    let channel = FlutterMethodChannel(name: "conduit/links", binaryMessenger: host.messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "takeLink" else { return result(FlutterMethodNotImplemented) }
      let link = self?.waiting
      self?.waiting = nil
      result(link)
    }
  }

  /// Keeps `url` for Dart, as a `conduit:` link, when it is one of the build's
  /// own scheme, and says whether it is. The widget's links are not: its plugin
  /// takes them, by the `homeWidget` item in their query. Nor is a stray
  /// sign-in redirect.
  func keep(_ url: URL) -> Bool {
    guard let given = url.scheme, given.lowercased() == scheme,
      !BrowserAuthBridge.isStrayCallback(url),
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .contains(where: { $0.name == "homeWidget" }) != true
    else { return false }
    waiting = "conduit" + url.absoluteString.dropFirst(given.count)
    channel?.invokeMethod("linkWaiting", arguments: nil)
    return true
  }
}
