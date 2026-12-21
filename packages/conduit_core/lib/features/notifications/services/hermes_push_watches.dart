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
///
/// A turn counts only what held when its run started ([startTurn]): the
/// plugin may have decided its reply before a later watch landed, and a
/// plugin whose version was being read again may have been rolled back.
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

  /// When each connection's plugin last answered that it doesn't know
  /// `unwatch` (older than 1.2.0).
  final Map<String, DateTime> _unwatchUnknownAt = <String, DateTime>{};

  /// How long a plugin that didn't know `unwatch` is left alone: an upgrade
  /// and a restart show after that.
  static const Duration unwatchRetryAfter = Duration(hours: 1);

  /// Whether a voice call's turn should end its session's watch on
  /// [connectionId]: always, unless the plugin just said it can't. Only the
  /// plugin knows whether another device watched the chat since an earlier
  /// call, so no earlier answer stands for a later turn.
  bool unwatchWanted(String connectionId) {
    final unknownAt = _unwatchUnknownAt[connectionId];
    return unknownAt == null ||
        _now().difference(unknownAt) >= unwatchRetryAfter;
  }

  /// Notes that the plugin of [connectionId] ended [sessionId]'s watch.
  void unwatched(String connectionId, String sessionId) =>
      _until.remove(_key(connectionId, sessionId));

  /// Notes that [connectionId]'s plugin doesn't know `unwatch`.
  void unwatchUnknown(String connectionId) =>
      _unwatchUnknownAt[connectionId] = _now();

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

  /// Whether any watch this app sent lasts now on [connectionId].
  bool anyWatched(String connectionId) {
    final now = _now();
    final prefix = '$connectionId|';
    return _until.entries.any(
      (entry) => entry.key.startsWith(prefix) && now.isBefore(entry.value),
    );
  }

  /// What each session's latest turn found as its run started.
  final Map<String, ({bool watched, bool versionSettled, bool? waitingPushed})>
  _turns = {};

  /// The connections whose plugin version is being read again.
  final Set<String> _versionReads = <String>{};

  /// Notes whether [connectionId]'s plugin version is being read again.
  void readingVersion(String connectionId, {required bool reading}) {
    if (reading) {
      _versionReads.add(connectionId);
    } else {
      _versionReads.remove(connectionId);
    }
  }

  /// The connections whose push subscription is being set up again.
  final Set<String> _resubscribing = <String>{};

  /// Notes whether [connectionId]'s push subscription is being set up again:
  /// the plugin may send a reply before it is live, so a turn starting then
  /// doesn't count on its watch.
  void resubscribing(String connectionId, {required bool on}) {
    if (on) {
      _resubscribing.add(connectionId);
    } else {
      _resubscribing.remove(connectionId);
    }
  }

  /// Notes that a turn in [sessionId] starts its run now: its reply counts
  /// as watched only if a watch holds now, outside a subscription's
  /// set-up ([resubscribing]), and the plugin's version as
  /// settled only if it isn't being read again now. [waitingPushed] is
  /// whether the connection's subscription asks for `waiting` now, when
  /// known: the plugin queues a prompt's push only for devices asking for
  /// it as the prompt opens.
  void startTurn(String connectionId, String sessionId, {bool? waitingPushed}) {
    _turns[_key(connectionId, sessionId)] = (
      watched:
          isWatched(connectionId, sessionId) &&
          !_resubscribing.contains(connectionId),
      versionSettled: !_versionReads.contains(connectionId),
      waitingPushed: waitingPushed,
    );
  }

  /// Whether `waiting` was subscribed as [sessionId]'s latest turn started
  /// its run; null when no turn noted it.
  bool? waitingPushedForTurn(String connectionId, String sessionId) =>
      _turns[_key(connectionId, sessionId)]?.waitingPushed;

  /// Whether [sessionId]'s latest turn counts as watched: a watch held when
  /// its run started, and still. A session with no turn noted counts its
  /// watch now.
  bool watchedForTurn(String connectionId, String sessionId) =>
      (_turns[_key(connectionId, sessionId)]?.watched ?? true) &&
      isWatched(connectionId, sessionId);

  /// Whether the plugin's version was settled when [sessionId]'s latest turn
  /// started its run (or, with no turn noted, is now).
  bool versionSettledForTurn(String connectionId, String sessionId) =>
      _turns[_key(connectionId, sessionId)]?.versionSettled ??
      !_versionReads.contains(connectionId);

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
    _unwatchUnknownAt.remove(connectionId);
    _turns.removeWhere((key, _) => key.startsWith('$connectionId|'));
    _versionReads.remove(connectionId);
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
/// pushes only while [watched]; [pluginVersion] is what the plugin reported,
/// and counts only when [versionSettled] (not being read again as the turn
/// started).
bool hermesPushCovers({
  required HermesBackendMode mode,
  required bool watched,
  required String? pluginVersion,
  required bool? sessionAuthority,
  bool versionSettled = true,
}) {
  if (mode == HermesBackendMode.responsesApi) return watched;
  if (sessionAuthority == false) return true;
  return watched &&
      versionSettled &&
      hermesPluginWatchesAnySession(pluginVersion);
}

/// Whether a plugin reporting [pluginVersion] pushes a watched session
/// whatever platform Hermes runs it as ([kHermesPluginWatchesAnySession]).
bool hermesPluginWatchesAnySession(String? pluginVersion) =>
    _hermesPluginAtLeast(pluginVersion, kHermesPluginWatchesAnySession);

/// The first plugin version that pushes `waiting`, a chat waiting for the
/// person's answer. Older ones drop a kind they don't know.
const String kHermesPluginPushesWaiting = '1.1.0';

/// Whether a plugin reporting [pluginVersion] pushes `waiting`
/// ([kHermesPluginPushesWaiting]).
bool hermesPluginPushesWaiting(String? pluginVersion) =>
    _hermesPluginAtLeast(pluginVersion, kHermesPluginPushesWaiting);

/// The first Hermes that fires the hooks a plugin pushes `waiting` from
/// (`on_human_input_request` and `_resolved`). The plugin installs on older
/// ones, which never fire them.
const String kHermesFiresPromptHooks = '0.21.6';

/// Whether a Hermes reporting [hermesVersion] fires the prompt hooks
/// ([kHermesFiresPromptHooks]).
bool hermesFiresPromptHooks(String? hermesVersion) =>
    _hermesPluginAtLeast(hermesVersion, kHermesFiresPromptHooks);

bool _hermesPluginAtLeast(String? pluginVersion, String first) {
  final version = pluginVersion == null
      ? null
      : ReleaseVersion.tryParse(pluginVersion);
  return version != null && version.compareTo(ReleaseVersion.parse(first)) >= 0;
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
