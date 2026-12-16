import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/release_notes/models/release_version.dart';
import 'package:riverpod/riverpod.dart';

/// The Hermes sessions the push plugin was told to watch, and until when.
///
/// The plugin pushes a reply in a session only while a watch for it lasts
/// (bar a `mobile` session of a dashboard without a session authority, which
/// it always pushes), so a turn that started before push was on, whose watch
/// failed, or that outlasted it, gets no push. Push records each watch the
/// plugin accepted here; the notification router then leaves the
/// background alert of such a session's reply to the push, and posts its
/// own for any other.
class HermesPushWatches {
  HermesPushWatches({DateTime Function() now = DateTime.now}) : _now = now;

  final DateTime Function() _now;

  /// When each watch ends, by `<connectionId>|<sessionId>`.
  final Map<String, DateTime> _until = <String, DateTime>{};

  /// Notes that the plugin of [connectionId] accepted a watch of [sessionId]
  /// lasting [ttl].
  void record(String connectionId, String sessionId, {required Duration ttl}) {
    final now = _now();
    _until.removeWhere((_, until) => !now.isBefore(until));
    _until[_key(connectionId, sessionId)] = now.add(ttl);
  }

  /// Whether a watch of [sessionId] on [connectionId] lasts now, and for at
  /// least [forAtLeast] more.
  bool isWatched(
    String connectionId,
    String sessionId, {
    Duration forAtLeast = Duration.zero,
  }) {
    final until = _until[_key(connectionId, sessionId)];
    return until != null && _now().add(forAtLeast).isBefore(until);
  }

  /// Each dashboard connection's wire, as its socket last said.
  final Map<String, bool> _sessionAuthority = <String, bool>{};

  /// Whether [connectionId]'s dashboard has a session authority: [live] when
  /// its socket says now, else what it said last in this run (so a legacy
  /// connection keeps its coverage when it is not the active one), else null.
  bool? sessionAuthority(String connectionId, {bool? live}) {
    if (live != null) _sessionAuthority[connectionId] = live;
    return _sessionAuthority[connectionId];
  }

  /// Forgets [connectionId]'s watches and wire: the connection now points
  /// at another server, profile or key.
  void forget(String connectionId) {
    _until.removeWhere((key, _) => key.startsWith('$connectionId|'));
    _sessionAuthority.remove(connectionId);
  }

  static String _key(String connectionId, String sessionId) =>
      '$connectionId|$sessionId';
}

/// The app's [HermesPushWatches]; it lives as long as the app does.
final hermesPushWatchesProvider = Provider<HermesPushWatches>(
  (ref) => HermesPushWatches(),
);

/// The first plugin version that pushes a watched session whatever platform
/// Hermes runs it as. Older ones answer a watch but push only an API server
/// session's.
const String kHermesPluginWatchesAnySession = '1.1.1';

/// Whether the push plugin is sure to push a Hermes reply, so the app can
/// leave the background alert to it.
///
/// An API server session pushes only while [watched]. On a dashboard, the
/// wire decides ([sessionAuthority], from its `gateway.ready`; null when not
/// known yet): without a session authority Conduit's chats are `mobile`
/// sessions, which every plugin pushes, watched or not. With one they are
/// `local` sessions, which a plugin from [kHermesPluginWatchesAnySession]
/// pushes only while [watched]; [pluginVersion] is what the plugin reported.
bool hermesPushCovers({
  required HermesBackendMode mode,
  required bool watched,
  required String? pluginVersion,
  required bool? sessionAuthority,
}) {
  if (mode == HermesBackendMode.responsesApi) return watched;
  if (sessionAuthority == false) return true;
  return watched && hermesPluginWatchesAnySession(pluginVersion);
}

/// Whether a plugin reporting [pluginVersion] pushes a watched session
/// whatever platform Hermes runs it as ([kHermesPluginWatchesAnySession]).
bool hermesPluginWatchesAnySession(String? pluginVersion) {
  final version = pluginVersion == null
      ? null
      : ReleaseVersion.tryParse(pluginVersion);
  return version != null &&
      version.compareTo(ReleaseVersion.parse(kHermesPluginWatchesAnySession)) >=
          0;
}

/// What [connectionId]'s dashboard socket said in its `gateway.ready` about a
/// session authority: null when [service] is not that connection's dashboard
/// service, or has not heard one since it last connected.
bool? hermesDashboardSessionAuthority(
  HermesBackendService? service,
  String connectionId,
) {
  if (service is! HermesDesktopApiService ||
      service.config.connectionId != connectionId) {
    return null;
  }
  final ready = service.rpc.readyPayload;
  return ready.isEmpty ? null : ready['session_authority'] == true;
}
