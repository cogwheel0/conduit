part of 'app_providers.dart';

// Server connection providers - optimized with caching
Duration? _doNotRetryServerConfigRead(int retryCount, Object error) => null;

@Riverpod(keepAlive: true, retry: _doNotRetryServerConfigRead)
Future<List<ServerConfig>> serverConfigs(Ref ref) async {
  final storage = ref.watch(optimizedStorageServiceProvider);
  return storage.getServerConfigsStrict();
}

@Riverpod(keepAlive: true)
Future<ServerConfig?> activeServer(Ref ref) async {
  final storage = ref.watch(optimizedStorageServiceProvider);
  final configs = await ref.watch(serverConfigsProvider.future);
  // A trusted-proxy login stages its validated config before committing the
  // active id and token. Never let the legacy fallback below auto-promote that
  // provisional row during an unrelated provider rebuild.
  final publishedConfigs = configs
      .where((config) => !storage.isUncommittedServerConfigCandidate(config))
      .toList(growable: false);

  if (publishedConfigs.isEmpty) return null;

  final activeId = await storage.getActiveServerId();
  // Parked for another account backend: no Open WebUI account is active
  // until one is chosen by id, the only saved one included.
  if (activeId == null && storage.isOpenWebUiParked) return null;

  ServerConfig? fallback;
  for (final config in publishedConfigs) {
    if (activeId != null && config.id == activeId) {
      return config;
    }
    if (fallback == null && config.isActive) {
      fallback = config;
    }
  }
  fallback ??= publishedConfigs.length == 1 ? publishedConfigs.first : null;
  if (fallback == null) return null;

  // Resolution must stay side-effect free. Persisting a fallback derived from
  // an async snapshot can race a server switch/auth transaction and overwrite
  // the newer active id after its lock is released.
  return fallback.isActive ? fallback : fallback.copyWith(isActive: true);
}

/// The active Open WebUI account id, changing only once a selection has
/// settled.
///
/// A switch re-resolves [activeServerProvider] through a loading state.
/// Anything keyed by the active account -- per-account settings, the sidebar
/// tab -- watches this instead, so it moves straight from one account to the
/// next without passing through "no account" in between.
final settledActiveAccountIdProvider =
    NotifierProvider<SettledActiveAccountId, String?>(
      SettledActiveAccountId.new,
    );

class SettledActiveAccountId extends Notifier<String?> {
  @override
  String? build() {
    ref.listen<AsyncValue<ServerConfig?>>(activeServerProvider, (_, next) {
      if (next.isLoading || !next.hasValue) return;
      final id = next.value?.id;
      if (id != state) state = id;
    });
    final current = ref.read(activeServerProvider);
    if (current.hasValue && !current.isLoading) return current.value?.id;
    final raw = PreferencesStore.getString(PreferenceKeys.activeServerId);
    return raw == null || raw.isEmpty ? null : raw;
  }
}

/// One saved Open WebUI account, as the account list shows it.
@immutable
final class OpenWebUiAccountEntry {
  const OpenWebUiAccountEntry({
    required this.account,
    required this.server,
    required this.summary,
    required this.isActive,
    required this.hasSession,
    this.servers = const [],
  });

  final OpenWebUiAccount account;
  final OpenWebUiServer server;
  final OpenWebUiAccountSummary summary;
  final bool isActive;

  /// Whether it can be switched to without signing in: it holds a token or a
  /// saved sign-in. False for an account that was signed out of, or whose
  /// sign-in was never finished.
  final bool hasSession;

  /// Every saved server, for [serverName].
  final List<OpenWebUiServer> servers;

  String get id => account.id;

  /// What [server] is called, told from the others saved.
  String get serverName => serverDisplayName(server, others: servers);
}

/// What to call the server a saved account's [config] reaches: what the
/// account list calls the server [accounts] file that account under.
///
/// [config] keeps the name the server was saved under when an address is
/// edited, since renaming it would rebuild the connection. Until the account
/// is listed, the route [config] is on stands for all of the server's.
String configServerDisplayName(
  ServerConfig config,
  List<OpenWebUiAccountEntry>? accounts,
) {
  final saved = accounts?.where((entry) => entry.id == config.id).firstOrNull;
  if (saved != null) return saved.serverName;
  return serverDisplayName(
    OpenWebUiServer(
      id: config.id,
      name: config.name,
      endpoints: [OpenWebUiEndpoint(id: config.id, url: config.url)],
    ),
  );
}

/// Every saved Open WebUI account, in the order they were added.
final openWebUiAccountsProvider = FutureProvider<List<OpenWebUiAccountEntry>>((
  ref,
) async {
  // Re-read whenever accounts or sessions change; both invalidate this.
  await ref.watch(serverConfigsProvider.future);
  final activeId = ref.watch(settledActiveAccountIdProvider);
  final summaries = ref.watch(openWebUiAccountSummariesProvider);
  final storage = ref.watch(optimizedStorageServiceProvider);
  final registry = await storage.getOpenWebUiRegistryStrict();
  final withSession = await storage.accountIdsWithSession();
  return [
    for (final account in registry.accounts)
      if (registry.server(account.serverId) case final server?)
        OpenWebUiAccountEntry(
          account: account,
          server: server,
          summary: summaries[account.id] ?? const OpenWebUiAccountSummary(),
          isActive: account.id == activeId,
          hasSession: withSession.contains(account.id),
          servers: registry.servers,
        ),
  ];
});

/// The browser sign-in settings of the server [config]'s account is on, or
/// joins when saved (see [OptimizedStorageService.browserSignInConfigFor]).
/// Re-read with [serverConfigsProvider]: invalidate that after
/// [OptimizedStorageService.setServerBrowserSignIn].
final browserSignInConfigProvider =
    FutureProvider.family<BrowserSignInConfig?, ServerConfig>((
      ref,
      config,
    ) async {
      await ref.watch(serverConfigsProvider.future);
      final storage = ref.watch(optimizedStorageServiceProvider);
      return storage.browserSignInConfigFor(config);
    });

final serverConnectionStateProvider = Provider<bool>((ref) {
  final activeServer = ref.watch(activeServerProvider);
  return activeServer.maybeWhen(
    data: (server) => server != null,
    orElse: () => false,
  );
});

/// Whether the *active* server reports a version newer than this app build is
/// known to support (see [ServerVersionCompat]).
///
/// The cached backend config is global, not per-server, so this warns only
/// when the config was fetched from the currently-active server
/// ([BackendConfig.serverId] matches). That makes the decision robust against
/// a stale config from a previously-active server — whether left over after a
/// server switch, an out-of-order refresh, or restored from disk on a cold
/// start — which would otherwise warn for a supported server.
///
/// Fails open while the active server or backend config is still loading, when
/// the config belongs to a different server, or when the version is unknown, so
/// the warning never flashes during startup or appears for a server whose
/// version we can't parse.
final serverIncompatibleProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = ref.watch(backendConfigProvider).asData?.value;
  if (activeId == null || config == null) return false;
  // Warn only on a config confirmed to belong to the active server — i.e. one
  // tagged (in _loadBackendConfig) with the active server id. Anything else
  // fails open:
  //  - a config tagged for a *different* server is stale after a switch and
  //    must not warn for the (possibly supported) new server;
  //  - a null serverId is a legacy cache written before tagging existed, or a
  //    not-yet-tagged fetch — we can't attribute it to a server, so we don't
  //    act on it.
  // The trade-off is that, right after upgrading the app while connected to an
  // unsupported server, the warning stays hidden until the refresh kicked off
  // in BackendConfigNotifier.build() returns a freshly-tagged config (~one
  // round-trip). That's intentional: a stale warning is more confusing than a
  // brief delay before showing a confirmed warning.
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.isUnsupported(config.version);
});

/// Whether the active Open WebUI server can mark a chat unread.
///
/// Fails open on the same terms as [serverIncompatibleProvider]: the action is
/// hidden only when a config confirmed to belong to the active server reports
/// a version older than [ServerVersionCompat.markChatUnreadVersion].
final chatMarkUnreadSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return true;
  if (config.serverId != activeId) return true;
  return ServerVersionCompat.isAtLeast(
    config.version,
    ServerVersionCompat.markChatUnreadVersion,
  );
});

/// Whether the active Open WebUI server can continue a stored answer
/// (Continue Response), on the same fail-open terms as
/// [chatMarkUnreadSupportedProvider].
final continueResponseSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return true;
  if (config.serverId != activeId) return true;
  return ServerVersionCompat.isAtLeast(
    config.version,
    ServerVersionCompat.continueResponseVersion,
  );
});

/// Whether the active Open WebUI server compacts long chats on request
/// (`features.enable_context_compaction`), as its web client offers Compact
/// only then. Off until the server's config says so.
final contextCompactionEnabledProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null || config.serverId != activeId) {
    return false;
  }
  return config.enableContextCompaction == true;
});

/// Whether the active Open WebUI server stores notes as pages, with their
/// attachments as links in the page content (0.12.5 and later).
///
/// Null until a config confirmed to belong to the active server reports a
/// version it can read: a note save must then find out from the server,
/// rather than guess either way.
final notePagesServerProvider = Provider<bool?>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = ref.watch(backendConfigProvider).asData?.value;
  if (activeId == null || config == null) return null;
  if (config.serverId != activeId) return null;
  return ServerVersionCompat.knownAtLeast(
    config.version,
    ServerVersionCompat.notePagesVersion,
  );
});

/// Whether the active Open WebUI server ties a temporary chat to the socket
/// session that started it (0.13.0 and later), so that such a chat cannot be
/// sent without a connected socket.
///
/// False until a config confirmed to belong to the active server reports such
/// a version: an older server answers a temporary chat over HTTP instead.
final temporaryChatNeedsSocketProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = ref.watch(backendConfigProvider).asData?.value;
  if (activeId == null || config == null) return false;
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.temporaryChatSessionVersion,
      ) ==
      true;
});

/// Whether the active Open WebUI server lets a knowledge base's owner set
/// file limits of its own (0.13.0 and later). False until a config confirmed
/// to belong to the active server reports such a version.
final knowledgeLimitsSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return false;
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.knowledgeLimitsVersion,
      ) ==
      true;
});

/// Whether the active Open WebUI server transcribes speech
/// ([BackendConfig.transcribes]). False until a config confirmed to belong to
/// it says so.
final serverTranscribesProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return false;
  return config.serverId == activeId && config.transcribes;
});

/// Whether the active Open WebUI server relays its terminals' events socket
/// and browser sessions (0.13.0 and later). False until a config confirmed to
/// belong to the active server reports such a version: an older server has
/// neither route, so its terminals refresh on demand and preview ports
/// through the plain port proxy.
final systemTerminalLiveFeaturesProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = ref.watch(backendConfigProvider).asData?.value;
  if (activeId == null || config == null) return false;
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.terminalLiveFeaturesVersion,
      ) ==
      true;
});

/// Whether the active Open WebUI server shows its machines' ports through
/// browser sessions (0.13.0 until 0.14.1). Otherwise a port preview goes
/// through the port proxy.
final systemTerminalBrowserFramesProvider = Provider<bool>((ref) {
  if (!ref.watch(systemTerminalLiveFeaturesProvider)) return false;
  final config = ref.watch(backendConfigProvider).asData?.value;
  return ServerVersionCompat.knownAtLeast(
        config?.version,
        ServerVersionCompat.machineBrowserFramesRemovedVersion,
      ) ==
      false;
});

/// Whether the active Open WebUI server's machines serve their ports through
/// its port proxy: until 0.14.2, and while the version is unknown, as the
/// proxy then answers for itself.
final systemTerminalPortProxyProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = ref.watch(backendConfigProvider).asData?.value;
  if (activeId == null || config == null || config.serverId != activeId) {
    return true;
  }
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.machinePortProxyRemovedVersion,
      ) !=
      true;
});

/// Whether the active Open WebUI server offers the coding agents on its
/// terminals as models (0.13.1 and later). False until a config confirmed to
/// belong to the active server reports such a version: an older server lists
/// no agents, so asking it would only fetch the model list twice.
final terminalAgentsSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return false;
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.terminalAgentsVersion,
      ) ==
      true;
});

/// Whether the active Open WebUI server runs a coding agent as a scheduled
/// task (0.13.3 and later). False until a config confirmed to belong to the
/// active server reports such a version.
final automationAgentsSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return false;
  if (config.serverId != activeId) return false;
  return ServerVersionCompat.knownAtLeast(
        config.version,
        ServerVersionCompat.automationAgentsVersion,
      ) ==
      true;
});

@Riverpod(keepAlive: true)
class BackendConfigNotifier extends _$BackendConfigNotifier {
  // AsyncNotifier instances survive dependency-triggered rebuilds. This must
  // be rebound on every build so auth/server transitions cannot either throw
  // on a second `late final` assignment or retain the prior storage owner.
  late OptimizedStorageService _storage;

  @override
  Future<BackendConfig?> build() async {
    _storage = ref.watch(optimizedStorageServiceProvider);
    // These ownership boundaries can change while ApiService itself remains
    // stable (same-server logout/login). Rebuild so a discarded stale refresh
    // is followed by a request owned by the new session.
    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.watch(openWebUiDatabaseAccessProvider);
    ref.watch(openWebUiCertifiedDatabaseServerProvider);
    ref.watch(activeServerProvider);
    final api = ref.watch(apiServiceProvider);
    // A token renewed for the same session rebuilds nothing.
    ref.listen<String?>(
      apiAuthTokenMirrorProvider,
      (_, _) => _readForRenewedSession(),
    );
    final cached = await _storage.getLocalBackendConfig();
    if (ref.mounted) {
      // The saved answer tells a send the server's memory default before
      // the refresh below answers, or when it fails.
      if (cached != null &&
          api != null &&
          cached.serverId == api.serverConfig.id) {
        api.seedMemoryDefault(cached);
        // And every client of the server its version, before one asks.
        OpenWebUiServerVersions.kept(api.serverConfig.url, cached.version);
      }
      // The cached config answers now; the refresh behind it may fail (a
      // server switch whose stored configs cannot be read, a storage write)
      // with nobody waiting on it, so it is logged rather than left to
      // escape. `refresh()` callers still get their error.
      _refreshInBackground();
    }
    return cached;
  }

  void _refreshInBackground() {
    final read = Object();
    _reading = read;
    _readWith = ref.read(apiAuthTokenMirrorProvider);
    unawaited(
      _refreshBackendConfig(join: true)
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'refresh-failed',
              scope: 'settings/backend-config',
              error: error,
              stackTrace: stackTrace,
            );
          })
          .whenComplete(() {
            if (!identical(_reading, read)) return;
            _reading = null;
            // The session may have been renewed meanwhile.
            _readForRenewedSession();
          }),
    );
  }

  /// The read under way that this notifier started by itself, if any, and the
  /// token of the session as the last one started.
  Object? _reading;
  String? _readWith;

  /// Reads the settings once more with the session's renewed token, whoever
  /// renewed it, while what is held is no answer to the session: none came
  /// yet, or it is as to nobody, its token having run out. A read under way
  /// goes again by itself, and is looked at once it is done.
  void _readForRenewedSession() {
    if (!ref.mounted || _reading != null) return;
    final token = ref.read(apiAuthTokenMirrorProvider);
    if (token == null || token == _readWith) return;
    if (_answersSession(state.value) ||
        !(ref.read(apiServiceProvider)?.renewalMayTellMore ?? false)) {
      return;
    }
    _refreshInBackground();
  }

  /// The answer shown, and one that came while the account was still settling,
  /// so that nobody could take it yet. What is old, and whether a session has
  /// had an answer, follows from these two.
  _ConfigAnswer? _shown;
  _ConfigAnswer? _waiting;

  /// Counts the asks: the place of each answer among them.
  int _asked = 0;

  bool _isOld(_ConfigAnswer answer) =>
      answer.asked < (_shown?.asked ?? 0) ||
      answer.asked < (_waiting?.asked ?? 0);

  /// Asks the server; null for no answer, or one older than what is held. With
  /// [join] the first answer to the session will do: a waiting one, if nothing
  /// was asked since, or that of a read under way.
  Future<_ConfigAnswer?> _ask(ApiService api, {required bool join}) async {
    if (_waiting case final waiting?
        when join &&
            waiting.asked == _asked &&
            waiting.isFor(api) &&
            _answersSession(waiting.config)) {
      return waiting;
    }
    final session = api.session;
    final asked = ++_asked;
    final config = await api.getBackendConfig(join: join);
    if (config == null) return null;
    final answer = _ConfigAnswer(api, session, asked, config);
    if (_isOld(answer)) return null;
    if (answer.isFor(api)) _waiting = answer;
    return answer;
  }

  /// What the server says to the session [api] sends as, for a caller that
  /// finds nothing held for it: the account may still be settling.
  Future<BackendConfig?> answerFor(ApiService api) async {
    final answer = await _ask(api, join: true) ?? _waiting ?? _shown;
    return answer != null && answer.isFor(api) ? answer.config : null;
  }

  /// Whether [config] is an answer to a session, and not one as to nobody.
  static bool _answersSession(BackendConfig? config) =>
      config != null &&
      (!config.hasAppSessions ||
          config.enableCalendar != null ||
          config.enableMemories != null);

  /// Asks the server anew: the answer is to a read that began after this call.
  /// With [firstWillDo], and while the session has had no answer yet, the read
  /// for it is shared instead: many ask at a start.
  Future<void> refresh({bool firstWillDo = false}) {
    final api = ref.mounted ? ref.read(apiServiceProvider) : null;
    final answered = api != null && (_shown?.isFor(api) ?? false);
    return _refreshBackendConfig(join: firstWillDo && !answered);
  }

  /// Stores a configuration that was just verified while connecting to
  /// [serverId]. This avoids a stale global cache hiding server-specific
  /// capability state during the first authenticated frame.
  Future<void> cacheForServer(BackendConfig config, String serverId) async {
    final api = ref.read(apiServiceProvider);
    if (api == null || api.serverConfig.id != serverId) return;
    final ownership = captureOpenWebUiCacheOwnership(
      ref,
      api: api,
      requireAuthenticated: false,
    );
    if (ownership == null) return;

    final tagged = config.copyWith(serverId: serverId);
    // Newer than any read under way.
    api.endSharedConfigReads();
    final checked = _ConfigAnswer(api, api.session, ++_asked, tagged);
    OpenWebUiServerVersions.kept(api.serverConfig.url, config.version);
    await _storage.saveLocalBackendConfig(tagged);
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return;

    final options = _resolveTransportAvailability(tagged);
    await _storage.saveLocalTransportOptions(options);
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return;
    if (_isOld(checked)) return;
    _shown = checked;
    state = AsyncData(tagged);
  }

  Future<void> _refreshBackendConfig({required bool join}) async {
    final loaded = await _loadBackendConfig(
      ref,
      ask: (api) => _ask(api, join: join),
    );
    if (loaded == null || !ref.mounted) {
      return;
    }
    final (:answer, :config, :ownership) = loaded;
    bool current() =>
        !_isOld(answer) && openWebUiCacheOwnershipIsCurrent(ref, ownership);
    if (!current()) return;

    await _storage.saveLocalBackendConfig(config);
    if (!current()) return;

    // Persist resolved transport options based on backend config
    final options = _resolveTransportAvailability(config);
    await _storage.saveLocalTransportOptions(options);
    if (!current()) return;
    if (identical(_waiting, answer)) _waiting = null;
    _shown = answer;
    state = AsyncData(config);
  }
}

/// What the server said to [session], as [api] asked it the [asked]th time.
final class _ConfigAnswer {
  const _ConfigAnswer(this.api, this.session, this.asked, this.config);

  final ApiService api;
  final Object session;
  final int asked;
  final BackendConfig config;

  bool isFor(ApiService other) =>
      identical(api, other) && session == other.session;
}

typedef _OwnedBackendConfig = ({
  _ConfigAnswer answer,
  BackendConfig config,
  OpenWebUiCacheOwnershipSnapshot ownership,
});

Future<_OwnedBackendConfig?> _loadBackendConfig(
  Ref ref, {
  required Future<_ConfigAnswer?> Function(ApiService api) ask,
}) async {
  if (!ref.mounted) return null;
  // The notifier's build method owns dependency subscriptions. Refresh can
  // also be invoked later by UI actions, where adding a new `watch` dependency
  // is invalid; take point-in-time values and fence their async result below.
  final api = ref.read(apiServiceProvider);
  if (api == null) {
    return null;
  }

  final server = await ref.read(activeServerProvider.future);
  if (!ref.mounted) return null;
  if (server == null) {
    return null;
  }
  if (api.serverConfig.id != server.id) return null;
  final ownership = captureOpenWebUiCacheOwnership(
    ref,
    api: api,
    requireAuthenticated: false,
  );
  if (ownership == null) return null;

  try {
    final answer = await ask(api);
    if (answer == null || !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return null;
    }
    final config = answer.config;
    final forcedMode = config.enforcedTransportMode;
    if (forcedMode != null) {
      final settings = ref.read(appSettingsProvider);
      if (settings.socketTransportMode != forcedMode) {
        unawaited(
          Future<void>.microtask(() async {
            if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return;
            await ref
                .read(appSettingsProvider.notifier)
                .setSocketTransportMode(forcedMode);
          }).catchError((Object error, StackTrace stackTrace) {
            // A preferences write refused while signing out, say.
            DebugLogger.error(
              'transport-mode-save-failed',
              scope: 'settings/backend-config',
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      }
    }
    // Tag the config with the server it was fetched from so the compatibility
    // warning can ignore a globally-cached config that belongs to a different
    // server (e.g. after a server switch, or a stale config restored on a
    // cold start). See serverIncompatibleProvider.
    return (
      answer: answer,
      config: config.copyWith(serverId: api.serverConfig.id),
      ownership: ownership,
    );
  } catch (_) {
    return null;
  }
}

/// Provides resolved socket transport options based on backend configuration.
///
/// This is a synchronous provider that:
/// - Returns cached transport options when backend config is not yet loaded
/// - Derives transport options from backend config once available
/// - Does NOT perform side effects (persistence is handled by BackendConfigNotifier)
///
/// The persistence of resolved options happens asynchronously when the
/// backend config is refreshed, ensuring the sync provider remains pure.
final socketTransportOptionsProvider = Provider<SocketTransportAvailability>((
  ref,
) {
  final storage = ref.watch(optimizedStorageServiceProvider);
  // Watches the answer, not the backend config: a refresh or a reload (an
  // auth change sends it through loading) that leaves the answer as it was
  // doesn't build this again. Building twice in one frame is what Riverpod's
  // debug check refuses (#1794).
  return ref.watch(
    backendConfigProvider.select(
      (backendConfig) => switch (backendConfig.maybeWhen(
        data: (value) => value,
        orElse: () => null,
      )) {
        // Cached value or defaults when config not available.
        null =>
          storage.getLocalTransportOptionsSync() ??
              const SocketTransportAvailability(
                allowPolling: true,
                allowWebsocketOnly: true,
              ),
        final config => _resolveTransportAvailability(config),
      },
    ),
  );
});

/// Whether what a full reset could not delete stays hidden although the
/// sign-out it was part of has been finished for a new sign-in: that clears
/// Open WebUI's data only. Until a sign-in is kept, a reset succeeds or the
/// app starts again, as [IncompleteLogoutFence] held it.
final failedResetHoldProvider = NotifierProvider<FailedResetHold, bool>(
  FailedResetHold.new,
);

final class FailedResetHold extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool held) {
    if (state != held) state = held;
  }
}

/// Whether Direct connections and Hermes are held back by an unfinished
/// sign-out ([incompleteLogoutFenceProvider]) or a reset that failed
/// ([failedResetHoldProvider]).
final deviceConnectionsHeldProvider = Provider<bool>(
  (ref) =>
      ref.watch(incompleteLogoutFenceProvider) ||
      ref.watch(failedResetHoldProvider),
);

/// Fail-closed process/restart fence for an incomplete logout.
///
/// A failed Keychain/preferences rewrite must not let an ApiService rebuild
/// from a still-unsanitized ServerConfig, reattach its Cookie header, or let
/// bootstrap restore a surviving bearer/credential. The marker remains set
/// until cleanup or a durable session commit establishes a new owner.
///
/// A sign-out of one account sets it and clears it inside the single hold of
/// storage's auth lock in which it clears that account's session and waits
/// for the WebView purge, before the server is told
/// (`OptimizedStorageService.signOutSession`). The crash recovery below reads
/// it only after taking that lock, so a refresh never sees it mid-sign-out.
/// It is left set when a process died in that hold, or when the sign-out
/// could not finish: then every saved sign-in is cleared (in the same hold,
/// or by the next refresh or start), as a failed sign-out always has.
/// Signing out of every account (Reset) sets it before asking the servers
/// and wipes everything.
@Riverpod(keepAlive: true)
final class IncompleteLogoutFence extends _$IncompleteLogoutFence {
  Future<void> _writeTail = Future<void>.value();
  bool _desiredSuppressed = false;
  int _writeGeneration = 0;

  @override
  bool build() {
    final stored =
        PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) ?? false;
    _desiredSuppressed = stored;
    return stored;
  }

  /// Latest requested durable state, including a write that is queued or
  /// currently blocked before SharedPreferences reflects it.
  bool get desiredSuppressed => _desiredSuppressed;

  /// Identifies whether an asynchronous completion still belongs to the most
  /// recent fence request. Older failures must not enqueue a fail-closed write
  /// over a newer checked clear that is establishing a valid session.
  int get requestGeneration => _writeGeneration;

  bool ownsRequest(int generation) => generation == _writeGeneration;

  void setSuppressed(bool suppressed) {
    if (state == suppressed) return;
    state = suppressed;
  }

  /// Updates the live request boundary first, then makes the fail-safe marker
  /// durable. Callers may recover from a failed preference flush while the
  /// in-memory suppression remains active.
  Future<bool> persist(bool suppressed, {bool publishState = true}) async {
    final generation = ++_writeGeneration;
    // A checked clear is not safe until its write succeeds. Keep both pending
    // intent and (when requested) the live boundary fail-closed while it is
    // queued/in flight. A newer request owns the final desired state.
    _desiredSuppressed = true;
    if (publishState) setSuppressed(true);
    final operation = _writeTail.then<bool>((_) async {
      if (!PreferencesStore.isReady) return false;
      final admitted = await PreferencesStore.putCheckedIf(
        PreferenceKeys.incompleteLogoutFence,
        suppressed ? true : null,
        // A fail-closed write is always safe. A clear must still own the most
        // recent request at SharedPreferences' synchronous mutation boundary.
        canWrite: () => suppressed || generation == _writeGeneration,
        bypassAppDataClearBarrier: true,
      );
      return admitted;
    });
    // A failed write must not poison the queue: later fail-closed writes still
    // need to reach durable preferences in invocation order.
    _writeTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    final succeeded = await operation;
    if (!suppressed && succeeded) {
      // A newer request makes this clear stale even though its own disk write
      // completed. It is still important to report the disk result accurately:
      // duplicate clear callers otherwise mistake a successful older write for
      // failure and enqueue a new fail-closed marker over the newer clear.
      // Security-sensitive publishers separately require desiredSuppressed to
      // be false before exposing authentication.
      if (generation == _writeGeneration) {
        _desiredSuppressed = false;
        if (publishState) setSuppressed(false);
      }
    }
    return succeeded;
  }
}
