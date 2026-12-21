import 'package:meta/meta.dart';

import '../utils/server_version_compat.dart';

/// The version each Open WebUI server gave, by its address, for every client
/// of it to read: what any client heard from its `/api/config`, or until one
/// has, what the app keeps of that server's config. A short-lived sign-in
/// client then knows it before it has asked anything itself. Another address
/// is another server.
abstract final class OpenWebUiServerVersions {
  static final Map<String, ({String version, bool heard})> _byAddress = {};

  /// [version] as the server at [serverUrl] just answered it: it replaces
  /// whatever was known, a kept version or an earlier answer (a server
  /// upgraded or downgraded meanwhile). Anything but a version string
  /// changes nothing.
  static void heard(String serverUrl, Object? version) {
    if (version is! String || version.trim().isEmpty) return;
    _byAddress[_key(serverUrl)] = (version: version.trim(), heard: true);
  }

  /// [version] from what the app keeps for the server at [serverUrl]: used
  /// only while nothing has been heard from the server itself, which may
  /// have changed since that config was kept.
  static void kept(String serverUrl, Object? version) {
    if (version is! String || version.trim().isEmpty) return;
    final key = _key(serverUrl);
    if (_byAddress[key]?.heard ?? false) return;
    _byAddress[key] = (version: version.trim(), heard: false);
  }

  /// Whether the server at [serverUrl] said a version from before 0.14.2's
  /// sessions. False when it has said nothing.
  static bool beforeSessions(String serverUrl) =>
      ServerVersionCompat.knownAtLeast(
        _byAddress[_key(serverUrl)]?.version,
        ServerVersionCompat.nativeSessionsVersion,
      ) ==
      false;

  /// Whether the server at [serverUrl] said 0.14.2 or later: its web
  /// sign-ins go through its own page. False when it has said nothing.
  static bool withSessions(String serverUrl) =>
      ServerVersionCompat.knownAtLeast(
        _byAddress[_key(serverUrl)]?.version,
        ServerVersionCompat.nativeSessionsVersion,
      ) ==
      true;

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

  /// The version known for the server at [serverUrl], as above, or null.
  static String? versionOf(String serverUrl) =>
      _byAddress[_key(serverUrl)]?.version;

  @visibleForTesting
  static void debugReset() => _byAddress.clear();
}
