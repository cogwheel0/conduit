import 'dart:async';
import 'dart:io';

import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show
        deviceDirectConnectionProfilesFutureProvider,
        effectiveDirectConnectionProfilesProvider,
        openWebUiDirectConnectionsAvailableProvider,
        openWebUiDirectConnectionsProvider;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider;
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/push_backend_factory.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart';
import 'package:conduit_core/features/push/services/hermes_watch_clients.dart';
import 'package:conduit_core/features/push/services/push_relay_client.dart';
import 'package:conduit_core/features/push/services/push_settings_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/push_platform_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

export 'package:conduit_core/features/push/services/push_plugin_auto_update.dart'
    show
        PushPluginUpdateFailure,
        PushPluginUpdateState,
        pushPluginUpdatesProvider;

export 'package:conduit_core/features/push/services/push_backend_factory.dart'
    show pushOpenWebUiFunctionSourceProvider;
export 'package:conduit_core/features/push/services/push_coordinator.dart';

/// The host's push capability: whatever `main` installed as
/// [PushPlatformPort.hostDefault]. Tests override it with a fake.
final pushPlatformPortProvider = Provider<PushPlatformPort>(
  (ref) => PushPlatformPort.hostDefault,
);

/// A backend no server pushes for: its replies alert only while the app
/// runs.
enum LocalAlertsBackend { libreChat, direct, apple }

/// The backends here that no server pushes for, for the Notifications page
/// to say so: LibreChat accounts, Direct connections, and Apple's models
/// where they are offered (Direct profiles of their own, which only the
/// effective list carries).
final localAlertsBackendsProvider = Provider<List<LocalAlertsBackend>>((ref) {
  final libreChat =
      ref.watch(libreChatRegistryProvider).value?.accounts.isNotEmpty ?? false;
  final profiles = <DirectConnectionProfile>[
    for (final profile
        in ref.watch(effectiveDirectConnectionProfilesProvider).value ??
            const <DirectConnectionProfile>[])
      if (profile.enabled) profile,
  ];
  bool apple(DirectConnectionProfile profile) =>
      profile.isAppleOnDevice || profile.isApplePrivateCloudCompute;
  return [
    if (libreChat) LocalAlertsBackend.libreChat,
    if (profiles.any((profile) => !apple(profile))) LocalAlertsBackend.direct,
    if (profiles.any(apple)) LocalAlertsBackend.apple,
  ];
});

/// The lines the Notifications page was last drawn with ([drawLocalAlerts]).
final _drawnLocalAlertsProvider =
    NotifierProvider<_DrawnLocalAlerts, List<LocalAlertsBackend>>(
      _DrawnLocalAlerts.new,
    );

class _DrawnLocalAlerts extends Notifier<List<LocalAlertsBackend>> {
  @override
  List<LocalAlertsBackend> build() => const [];

  void drew(List<LocalAlertsBackend> lines) => state = lines;
}

/// The backend lines for the Notifications page to draw now, kept as what
/// it was drawn with for [localAlertsLoaded]. [ref] is a `Ref` or a
/// `ProviderContainer`.
List<LocalAlertsBackend> drawLocalAlerts(dynamic ref) {
  final lines =
      ref.read(localAlertsBackendsProvider) as List<LocalAlertsBackend>;
  (ref.read(_drawnLocalAlertsProvider.notifier) as _DrawnLocalAlerts).drew(
    lines,
  );
  return lines;
}

/// Waits for what [localAlertsBackendsProvider] reads to load: the
/// LibreChat accounts, this device's Direct profiles (Apple's included),
/// and the Direct connections the Open WebUI account saved on its server.
/// True when the page was drawn with other lines than those now
/// ([drawLocalAlerts]), so it draws again. [ref] is a `Ref` or a
/// `ProviderContainer`.
Future<bool> localAlertsLoaded(dynamic ref) async {
  try {
    await Future.wait<Object?>([
      ref.read(libreChatRegistryProvider.future) as Future<Object?>,
      ref.read(deviceDirectConnectionProfilesFutureProvider.future)
          as Future<Object?>,
      if (ref.read(openWebUiDirectConnectionsAvailableProvider) as bool)
        ref.read(openWebUiDirectConnectionsProvider.future) as Future<Object?>,
    ]).timeout(const Duration(seconds: 5));
  } catch (_) {
    // What could not load counts as absent, as the page drew it.
  }
  final drawn = ref.read(_drawnLocalAlertsProvider) as List<LocalAlertsBackend>;
  final now = ref.read(localAlertsBackendsProvider) as List<LocalAlertsBackend>;
  return drawn.length != now.length || !drawn.every(now.contains);
}

/// The push relay, or null in a build without `CONDUIT_PUSH_RELAY_URL`.
final pushRelayClientProvider = Provider<PushRelayClient?>((ref) {
  if (kConduitPushRelayUrl.isEmpty) return null;
  final client = PushRelayClient(baseUrl: kConduitPushRelayUrl);
  ref.onDispose(client.close);
  return client;
});

final pushSettingsStoreProvider = Provider<PushSettingsStore>(
  (ref) => const PushSettingsStore(),
);

final pushBackendFactoryProvider = Provider<PushBackendFactory>(
  (ref) => AppPushBackendFactory(ref),
);

/// The English display strings, used until the host supplies localized ones.
const Map<String, String> kPushDefaultStrings = {
  'fallbackTitle': 'Conduit',
  'fallbackBody': 'New notification',
  'replyTitle': 'New reply',
  'replyFailedTitle': 'Reply failed',
  'replyFailedBody': "The reply couldn't be finished.",
  'channelTitle': 'New message',
  'cronTitle': 'Scheduled task',
  'cronFailedBody': 'The scheduled task failed.',
  'testTitle': 'Push notifications work',
  'testBody': 'This test notification came from your server.',
  'waitingTitle': 'A chat is waiting',
  'waitingBody': 'Waiting for your answer',
  'calendarTitle': 'Untitled Event',
  'calendarStartsAt': 'Starts at {time}',
};

/// The strings the platform shows a push with when it has no title of its
/// own. The core cannot localize; the host binds this to the app's language.
final pushLocalizedStringsProvider = Provider<Map<String, String>>(
  (ref) => kPushDefaultStrings,
);

/// How this device describes itself to servers.
final class PushDeviceDescription {
  const PushDeviceDescription({required this.label, required this.platform});

  /// Shown to the user's server next to the subscription, e.g. `iOS`.
  final String label;

  /// `ios` or `android`.
  final String platform;

  static PushDeviceDescription current() {
    if (Platform.isIOS) {
      return const PushDeviceDescription(label: 'iOS', platform: 'ios');
    }
    if (Platform.isAndroid) {
      return const PushDeviceDescription(label: 'Android', platform: 'android');
    }
    final os = Platform.operatingSystem;
    return PushDeviceDescription(label: os, platform: os);
  }
}

final pushDeviceDescriptionProvider = Provider<PushDeviceDescription>(
  (ref) => PushDeviceDescription.current(),
);

/// How long the coordinator waits for things. Tests shorten these.
final class PushTimings {
  const PushTimings({
    this.testTimeout = const Duration(seconds: 20),
    this.testPollInterval = const Duration(seconds: 1),
    this.unsubscribeTimeout = const Duration(seconds: 4),
    this.signOutTimeout = const Duration(seconds: 5),
    this.releaseWait = const Duration(seconds: 2),
    this.restartPollInterval = const Duration(seconds: 3),
    this.restartPollTimeout = const Duration(minutes: 2),
    this.fullReconcileInterval = const Duration(hours: 24),
    this.resumeRetryInterval = const Duration(minutes: 1),
    this.relayInfoMaxAge = const Duration(hours: 1),
  });

  /// How long a test push may take to arrive.
  final Duration testTimeout;

  /// How often the platform is asked for decrypted test nonces meanwhile.
  final Duration testPollInterval;

  /// How long removing a subscription from a server may take.
  final Duration unsubscribeTimeout;

  /// How long a sign-out waits for push cleanup before revoking the session.
  final Duration signOutTimeout;

  /// How long a removal waits for a running setup of the same target.
  final Duration releaseWait;
  final Duration restartPollInterval;
  final Duration restartPollTimeout;

  /// How often every target is checked against its server (which also keeps
  /// the server's `seen` fresh).
  final Duration fullReconcileInterval;

  /// The least time between two automatic retries of a target that is not
  /// on.
  final Duration resumeRetryInterval;
  final Duration relayInfoMaxAge;
}

final pushTimingsProvider = Provider<PushTimings>((ref) => const PushTimings());

final pushClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Set once the push coordinator has started. [pushStateIfUsedProvider]
/// watches it, because `ref.exists` does not subscribe: without it, an
/// answer of null computed before the coordinator started would stay.
final pushCoordinatorStartedProvider =
    NotifierProvider<PushCoordinatorStarted, bool>(PushCoordinatorStarted.new);

final class PushCoordinatorStarted extends Notifier<bool> {
  @override
  bool build() => false;

  void markStarted() {
    if (!state) state = true;
  }
}

/// Push's state for UI outside the push settings, such as the Accounts page
/// and the Hermes job editor: null where push was never turned on and the
/// coordinator has not started, so those screens never start push
/// themselves. In the app the coordinator is started shortly after launch,
/// and this follows it from then on, including when it starts after this
/// was first read.
final pushStateIfUsedProvider = Provider<PushState?>((ref) {
  final started = ref.watch(pushCoordinatorStartedProvider);
  if (!started &&
      !ref.read(pushCoordinatorProvider.exists) &&
      PreferencesStore.getBool(PreferenceKeys.pushEnabled) != true) {
    return null;
  }
  return ref.watch(pushCoordinatorProvider);
});

/// Whether the Notifications page has anything for a user without an Open
/// WebUI account: a saved Hermes connection (its replies and scheduled tasks
/// notify), or push turned on (it can always be turned off there).
final notificationsWithoutAccountProvider = Provider<bool>((ref) {
  if (ref.watch(hermesConnectionsProvider).isNotEmpty) return true;
  return ref.watch(pushStateIfUsedProvider)?.enabled ?? false;
});

/// The Open WebUI account whose live client holds a token, or null.
///
/// Push reaches the active account through that client, which may not be up
/// yet when push first runs after launch; the coordinator retries an account
/// that needed sign-in once its session is.
final pushActiveOpenWebUiSessionProvider = Provider<String?>((ref) {
  final api = ref.watch(apiServiceProvider);
  final token = api?.authToken;
  if (api == null || token == null || token.isEmpty) return null;
  return api.serverConfig.id;
});

/// Every account and connection push covers, in the order the app lists
/// them: every saved Open WebUI account (signed out ones show as needing
/// sign-in), then every saved Hermes connection while Hermes is on.
final pushTargetsProvider = FutureProvider<List<PushTarget>>((ref) async {
  final hermesEnabled = ref.watch(
    hermesConfigProvider.select((config) => config.enabled),
  );
  final connections = ref.watch(hermesConnectionsProvider);
  final accounts = await ref.watch(openWebUiAccountsProvider.future);
  return [
    for (final entry in accounts)
      OpenWebUiPushTarget(
        accountId: entry.id,
        label: _accountLabel(
          entry.summary.email,
          entry.summary.name,
          entry.serverName,
        ),
        hasSession: entry.hasSession,
        userId: entry.account.userId,
      ),
    if (hermesEnabled)
      for (final connection in connections) hermesPushTargetOf(connection),
  ];
});

/// The push target of the saved Hermes [connection].
HermesPushTarget hermesPushTargetOf(HermesConnectionProfile connection) =>
    HermesPushTarget(
      connectionId: connection.id,
      label: connection.name,
      baseUrl: connection.baseUrl,
      mode: connection.mode,
      desktopProfile: connection.desktopProfile,
      credentialsRevision: connection.documentTrustPrincipalId,
    );

String _accountLabel(String? email, String? name, String serverName) {
  for (final value in [email, name, serverName]) {
    final text = value?.trim();
    if (text != null && text.isNotEmpty) return text;
  }
  return serverName;
}

/// Runs before Open WebUI sessions are revoked, so the account's
/// subscription can still be removed from its server with its own token.
///
/// Bounded by [PushTimings.signOutTimeout] and never throws: a sign-out must
/// not wait on, or fail because of, push. Cheap when push was never used.
final class PushSignOutHook {
  const PushSignOutHook(this._ref);

  final Ref _ref;

  /// Whether push was ever set up on this device. Without it the hooks
  /// return at once, and callers that must not yield can skip them.
  bool get inUse =>
      PreferencesStore.getBool(PreferenceKeys.pushEnabled) == true ||
      (PreferencesStore.getString(PreferenceKeys.pushTargets)?.isNotEmpty ??
          false);

  /// Before signing out of the Open WebUI account [accountId].
  Future<void> beforeOpenWebUiSignOut(String accountId) =>
      _run(() => _coordinator.releaseOpenWebUiAccounts([accountId]));

  /// After [beforeOpenWebUiSignOut], when the account was not signed out of:
  /// its push is set up again. Not waited for.
  void openWebUiStays(String accountId) => unawaited(
    _run(() => _coordinator.setUpAgain(PushTarget.openWebUiScope(accountId))),
  );

  /// Before signing out of everything and clearing the app's data.
  Future<void> beforeFullSignOut() => _run(() => _coordinator.releaseAll());

  /// Before the saved Hermes connection [connectionId] is deleted.
  Future<void> beforeHermesConnectionRemoved(String connectionId) =>
      _run(() => _coordinator.releaseHermesConnection(connectionId));

  PushCoordinator get _coordinator =>
      _ref.read(pushCoordinatorProvider.notifier);

  Future<void> _run(Future<void> Function() body) async {
    if (!inUse) return;
    try {
      await body().timeout(_ref.read(pushTimingsProvider).signOutTimeout);
    } catch (error) {
      DebugLogger.warning(
        'push-sign-out-cleanup-incomplete',
        scope: 'push',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}

final pushSignOutHookProvider = Provider<PushSignOutHook>(PushSignOutHook.new);

/// Tells the Hermes plugin that Conduit started a reply in [sessionId] on
/// [connectionId], so it pushes when the reply finishes. Answers a future
/// when the turn should wait for the plugin to take the watch (its session's
/// first, see [PushCoordinator.watchHermesSession]); it never throws.
typedef PushHermesSessionWatch = FutureOr<void> Function(
  String connectionId,
  String sessionId,
);

/// [pushHermesSessionWatchProvider] and [pushHermesSessionUnwatchProvider]
/// for a host that holds no push subscription of its own (the Mac's
/// `conduitd`): every Hermes turn's session is watched, and a voice call's
/// ended, with the phone's own watch code, and the plugin pushes to
/// whichever devices are subscribed on the profile, or to none. A dashboard
/// without a session authority pushes Conduit's chats without a watch. They
/// never throw, and a failed request leaves the turn alone.
List<Override> hermesSessionWatchWithoutPush() => [
  pushHermesSessionWatchProvider.overrideWith((ref) {
    return (connectionId, sessionId) {
      final target = _savedHermesTarget(ref, connectionId);
      if (target == null) return null;
      final watches = ref.read(hermesPushWatchesProvider);
      if (target.mode == HermesBackendMode.desktopGateway &&
          watches.sessionAuthority(connectionId) == false) {
        return null;
      }
      // No plugin version is read here (that is one more request): a
      // dashboard's first turn waits for its watch's own answer anyway.
      final worthWaiting = HermesWatchClients.worthWaiting(
        watches,
        target,
        sessionId,
        null,
        unknownVersionWaits: true,
      );
      final sent = ref
          .read(_hostWatchClientsProvider)
          .sendWatch(target, sessionId, watches)
          .then<void>((_) {}, onError: _logWatchFailure);
      return worthWaiting ? sent : null;
    };
  }),
  pushHermesSessionUnwatchProvider.overrideWith((ref) {
    return (connectionId, sessionId) {
      final target = _savedHermesTarget(ref, connectionId);
      if (target == null) return null;
      return ref
          .read(_hostWatchClientsProvider)
          .sendUnwatch(target, sessionId, ref.read(hermesPushWatchesProvider))
          ?.then<void>((_) {}, onError: _logWatchFailure);
    };
  }),
];

/// The Hermes clients a host without push sends its watches through.
final _hostWatchClientsProvider = Provider<HermesWatchClients>((ref) {
  // An edited connection keeps its id: what its old server answers late, or
  // a request still queued for it, must not count for the new one. This
  // provider is only read, so the listener below hears an edit when the
  // connections are next read: `saved` reads them for each request.
  final clients = HermesWatchClients(
    ref.read(pushBackendFactoryProvider).open,
    saved: (target) =>
        _savedHermesTarget(ref, target.connectionId)?.serverIdentity ==
        target.serverIdentity,
  );
  ref.listen<List<HermesConnectionProfile>>(hermesConnectionsProvider, (
    previous,
    next,
  ) {
    clients.retireMoved(
      [...?previous?.map(hermesPushTargetOf)],
      {for (final target in next.map(hermesPushTargetOf)) target.scope: target},
      ref.read(hermesPushWatchesProvider),
    );
  });
  ref.onDispose(clients.close);
  return clients;
});

HermesPushTarget? _savedHermesTarget(Ref ref, String connectionId) {
  final connection = ref
      .read(hermesConnectionsProvider)
      .where((saved) => saved.id == connectionId)
      .firstOrNull;
  return connection == null ? null : hermesPushTargetOf(connection);
}

void _logWatchFailure(Object error) => DebugLogger.warning(
  'push-hermes-watch-failed',
  scope: 'push',
  data: {'errorType': error.runtimeType.toString()},
);

final pushHermesSessionWatchProvider = Provider<PushHermesSessionWatch>((ref) {
  return (connectionId, sessionId) {
    if (PreferencesStore.getBool(PreferenceKeys.pushEnabled) != true) {
      return null;
    }
    try {
      return ref
          .read(pushCoordinatorProvider.notifier)
          .watchHermesSession(connectionId, sessionId);
    } catch (error) {
      DebugLogger.warning(
        'push-hermes-watch-failed',
        scope: 'push',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  };
});

/// Asks the Hermes plugin to end [sessionId]'s watch on [connectionId]: a
/// voice call answers in it now, and its reply is heard. Answers a future
/// when a request was sent; it never throws.
typedef PushHermesSessionUnwatch = FutureOr<void> Function(
  String connectionId,
  String sessionId,
);

final pushHermesSessionUnwatchProvider = Provider<PushHermesSessionUnwatch>((
  ref,
) {
  return (connectionId, sessionId) {
    if (PreferencesStore.getBool(PreferenceKeys.pushEnabled) != true) {
      return null;
    }
    try {
      return ref
          .read(pushCoordinatorProvider.notifier)
          .unwatchHermesSession(connectionId, sessionId);
    } catch (error) {
      DebugLogger.warning(
        'push-hermes-unwatch-failed',
        scope: 'push',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    return null;
  };
});
