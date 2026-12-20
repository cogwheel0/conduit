import 'package:meta/meta.dart';

import '../utils/server_version_compat.dart';

/// The version each Open WebUI server last gave, by its address, for every
/// client of it to read: what any client heard from its `/api/config`, and
/// what the app keeps of that server's config. A short-lived sign-in client
/// then knows it before it has asked anything itself. Each newer answer for
/// an address replaces the one before; another address is another server.
abstract final class OpenWebUiServerVersions {
  static final Map<String, String> _byAddress = {};

  /// [version] as the server at [serverUrl] gave it. Anything but a
  /// version string changes nothing.
  static void note(String serverUrl, Object? version) {
    if (version is! String || version.trim().isEmpty) return;
    _byAddress[_key(serverUrl)] = version.trim();
  }

  /// Whether the server at [serverUrl] said a version from before 0.14.2's
  /// sessions. False when it has said nothing.
  static bool beforeSessions(String serverUrl) =>
      ServerVersionCompat.knownAtLeast(
        _byAddress[_key(serverUrl)],
        ServerVersionCompat.nativeSessionsVersion,
      ) ==
      false;

  static String _key(String serverUrl) {
    final trimmed = serverUrl.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority) return trimmed;
    final path = uri.path.endsWith('/')
        ? uri.path.substring(0, uri.path.length - 1)
        : uri.path;
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port$path';
  }

  @visibleForTesting
  static void debugReset() => _byAddress.clear();
}
