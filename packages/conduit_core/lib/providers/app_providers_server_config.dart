part of 'app_providers.dart';

// Server connection providers - optimized with caching
Duration? _doNotRetryServerConfigRead(int retryCount, Object error) => null;

@Riverpod(keepAlive: true, retry: _doNotRetryServerConfigRead)
Future<List<ServerConfig>> serverConfigs(Ref ref) async {
  final storage = ref.watch(optimizedStorageServiceProvider);
  return storage.getServerConfigsStrict();
}

/// Shows session headers just saved for the active server at once.
final savedSessionHeadersProvider = Provider<SavedSessionHeaders>(
  SavedSessionHeaders._,
);

final class SavedSessionHeaders {
  SavedSessionHeaders._(this._ref);

  final Ref _ref;

  /// What the next build of [activeServerProvider] shows without reading it.
  ServerConfig? _server;

  /// [server] was saved with [headers] in place of its session headers: every
  /// new request goes out with them from here on. Where the active server is
  /// being read again, that reading still says what it is.
  void saved(ServerConfig server, Map<String, String> headers) {
    final container = _ref.container;
    final now = container.read(activeServerProvider);
    final shown = now.value;
    // Read again with its client still in use, unless for another account.
    final readAgain =
        now.isRefreshing &&
        PreferencesStore.getString(PreferenceKeys.activeServerId) == server.id;
    if ((!now.isLoading || readAgain) &&
        shown != null &&
        shown.id == server.id &&
        OpenWebUiEndpoint.fromConfig(
          shown,
        ).sameConnection(OpenWebUiEndpoint.fromConfig(server))) {
      _server = withSessionHeaders(shown, headers);
    }
    container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider)
      // Built here and now: a later build is for another reason.
      ..read(activeServerProvider);
    _server = null;
    if (readAgain) container.invalidate(activeServerProvider);
  }
}

@Riverpod(keepAlive: true)
FutureOr<ServerConfig?> activeServer(Ref ref) {
  final saved = ref.read(savedSessionHeadersProvider)._server;
  if (saved == null) return _readActiveServer(ref);
  // Built again when reading it would be.
  ref
    ..watch(optimizedStorageServiceProvider)
    ..watch(serverConfigsProvider.future);
  return saved;
}

Future<ServerConfig?> _readActiveServer(Ref ref) async {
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

/// Another value once somebody else has signed in to the active Open WebUI
/// account. Its id stays then: whatever holds something of the account's, and
/// goes by the id for "another account", asks this too. The same person signing
/// in again changes nothing, however long nobody was signed in.
///
/// The value is one for all accounts, and only tells that it happened: whose
/// something held is, is [ActiveAccountHolder.of] its account.
final activeAccountHolderProvider = NotifierProvider<ActiveAccountHolder, int>(
  ActiveAccountHolder.new,
);

/// The active Open WebUI account, and who has it: by [Object.==] another one
/// with another account, or another person in the same one.
final activePersonProvider = Provider<({String? account, int holder})>(
  (ref) {
    ref.watch(activeAccountHolderProvider);
    final account = ref.watch(settledActiveAccountIdProvider);
    return (
      account: account,
      holder: ref.read(activeAccountHolderProvider.notifier).of(account),
    );
  },
);

class ActiveAccountHolder extends Notifier<int> {
  String? _account;
  String? _person;
  final _of = <String, int>{};

  /// Another value once somebody else has signed in to [account].
  int of(String? account) => _of[account] ?? 0;

  @override
  int build() {
    // The container's: this provider's own would pause while nothing on screen
    // watches it.
    final auth = ref.container.listen(authStateManagerProvider, (_, next) {
      if (_takesOver(next)) state++;
    });
    ref.onDispose(auth.close);
    _takesOver(ref.read(authStateManagerProvider));
    return 0;
  }

  bool _takesOver(AsyncValue<AuthState> value) {
    final auth = value.asData?.value;
    final person = auth?.user?.id.trim() ?? '';
    if (auth == null || !auth.isAuthenticated || person.isEmpty) return false;
    final account = auth.account ?? ref.read(settledActiveAccountIdProvider);
    final before = account == _account ? _person : _ownerOf(account);
    _account = account;
    _person = person;
    if (account == null || before == null || before == person) return false;
    _of[account] = of(account) + 1;
    // Before anything reads them for the one who comes.
    unawaited(_forgetChoices(account));
    // What was posted for the one before goes as after a sign-out.
    scheduleMicrotask(() {
      if (ref.mounted) notifyHostSignedOut(ref, account);
    });
    return true;
  }

  /// Whose the data of [account] is, as an earlier run left it.
  String? _ownerOf(String? account) {
    if (account == null) return null;
    final owner = ref
        .read(openWebUiAccountOwnerMarkerStoreProvider)
        .read(account)
        ?.userId
        .trim();
    return owner == null || owner.isEmpty ? null : owner;
  }

  Future<void> _forgetChoices(String account) async {
    try {
      await clearOpenWebUiAccountChoices(account);
    } catch (error) {
      DebugLogger.error(
        'account-choices-not-forgotten',
        scope: 'auth/accounts',
        error: error,
      );
    }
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

/// Whether the active Open WebUI server takes the skills of a chat's terminal,
/// on the same fail-open terms as [chatMarkUnreadSupportedProvider].
final terminalSkillsSupportedProvider = Provider<bool>((ref) {
  final activeId = ref.watch(activeServerProvider).asData?.value?.id;
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (activeId == null || config == null) return true;
  if (config.serverId != activeId) return true;
  return ServerVersionCompat.isAtLeast(
    config.version,
    ServerVersionCompat.terminalSkillsVersion,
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
    final held = api == null || !ref.mounted ? null : await _heldFor(api);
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
      if (held != null) {
        // A start builds this several times while one session settles, and
        // keeps nothing before the account is known. So the answer shown stays,
        // and is saved for whose it is; the server isn't asked again.
        _handOn();
        return held;
      }
      // The cached config answers now; the refresh behind it may fail (a
      // server switch whose stored configs cannot be read, a storage write)
      // with nobody waiting on it, so it is logged rather than left to
      // escape. `refresh()` callers still get their error.
      _refreshInBackground();
    }
    return cached;
  }

  /// Takes the answer shown once more, in its place among the reads, and then
  /// a newer read under way: whoever began that may have lost the account.
  void _handOn() {
    final shown = _shown!;
    final again = _ConfigRead(
      shown.api,
      shown.session,
      shown.order,
      shown.answer,
    );
    if (_newest?.order == shown.order) _newest = again;
    for (final read in {again, ?_newest}) {
      unawaited(_take(read).catchError(_logFailure));
    }
  }

  void _refreshInBackground({bool join = true}) {
    final read = Object();
    _reading = read;
    _readWith = ref.read(apiAuthTokenMirrorProvider);
    unawaited(
      _refreshBackendConfig(join: join)
          .catchError(_logFailure)
          .whenComplete(() {
            if (!identical(_reading, read)) return;
            _reading = null;
            // The session may have been renewed meanwhile.
            _readForRenewedSession();
          }),
    );
  }

  static void _logFailure(Object error, StackTrace stackTrace) =>
      DebugLogger.error(
        'refresh-failed',
        scope: 'settings/backend-config',
        error: error,
        stackTrace: stackTrace,
      );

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
    _refreshInBackground(join: false);
  }

  /// The newest read begun, and the one whose answer is shown. Who may share a
  /// read, and which answer is old, follows from these two.
  _ConfigRead? _newest;
  _ConfigRead? _shown;
  int _reads = 0;

  /// The session in use, a renewed token being the same one.
  String? get _session =>
      openWebUiSessionKey(ref.read(apiAuthTokenMirrorProvider));

  /// Whether the answer shown was asked for by [api]'s session.
  bool _answered(ApiService api) => _shown?.isFor(api, _session) ?? false;

  /// The answer shown, if it is one to [api]'s session and not as to nobody.
  Future<BackendConfig?> _heldFor(ApiService api) async {
    while (_answered(api)) {
      final shown = _shown;
      final said = await shown?.answer;
      if (!ref.mounted) return null;
      if (!identical(_shown, shown)) continue;
      return _answered(api) && _answersSession(said)
          ? said?.copyWith(serverId: api.serverConfig.id)
          : null;
    }
    return null;
  }

  /// A new read for [api]'s session. With [join] its first answer will do: that
  /// of the newest read, as long as nobody has shown it.
  _ConfigRead _read(ApiService api, {required bool join}) {
    if (_newest case final newest?
        when join &&
            newest.order != _shown?.order &&
            newest.isFor(api, _session)) {
      return newest;
    }
    final read = _ConfigRead(
      api,
      _session,
      ++_reads,
      Future.sync(api.getBackendConfig),
    );
    _newest = read;
    void failed() {
      if (identical(_newest, read)) _newest = null;
    }

    read.answer.then<void>(
      (config) => config == null ? failed() : null,
      onError: (Object _) => failed(),
    );
    return read;
  }

  /// What the server says to the session [api] sends as, for a caller that
  /// finds nothing held for it: the account may still be settling. It doesn't
  /// wait for the answer to be saved, and is never older than what is shown.
  /// Null once another session is in use.
  Future<BackendConfig?> answerFor(ApiService api) async {
    final read = _read(api, join: true);
    unawaited(_take(read).catchError(_logFailure));
    final config = await read.answer;
    if (!ref.mounted || !read.isFor(ref.read(apiServiceProvider), _session)) {
      return null;
    }
    final shown = _shown;
    return shown != null &&
            shown.order > read.order &&
            shown.isFor(api, _session)
        ? shown.answer
        : config;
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
  Future<void> refresh({bool firstWillDo = false}) =>
      _refreshBackendConfig(join: firstWillDo);

  /// Stores a configuration that was just verified while connecting to
  /// [serverId]. This avoids a stale global cache hiding server-specific
  /// capability state during the first authenticated frame. The check was made
  /// before the sign-in began: an answer shown to this session since is newer.
  Future<void> cacheForServer(BackendConfig config, String serverId) async {
    final api = ref.read(apiServiceProvider);
    if (api == null || api.serverConfig.id != serverId) return;
    if (_answered(api)) return;
    final ownership = captureOpenWebUiCacheOwnership(
      ref,
      api: api,
      requireAuthenticated: false,
    );
    if (ownership == null) return;

    final tagged = config.copyWith(serverId: serverId);
    // Newer than any read under way, and shared by nobody.
    final checked = _ConfigRead(api, _session, ++_reads, Future.value(tagged));
    _newest = checked;
    OpenWebUiServerVersions.kept(api.serverConfig.url, config.version);
    await _publish(checked, tagged, ownership);
  }

  /// [cacheForServer] for a check made before a sign-in that begins now, once
  /// what is saved was read. A session begun by then has an answer of its own
  /// on the way, which the check must not take the place of.
  Future<void> cacheBeforeSignIn(BackendConfig config, String serverId) async {
    final before = _session;
    await future;
    if (!ref.mounted || _session != before) return;
    await cacheForServer(config, serverId);
  }

  Future<void> _refreshBackendConfig({required bool join}) async {
    if (!ref.mounted) return;
    // The notifier's build method owns dependency subscriptions. Refresh can
    // also be invoked later by UI actions, where adding a new `watch`
    // dependency is invalid; take point-in-time values and fence their async
    // result below.
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final firstWillDo = join && !_answered(api);
    final server = await ref.read(activeServerProvider.future);
    if (!ref.mounted || api.serverConfig.id != server?.id) return;
    if (firstWillDo && await _heldFor(api) != null) return;
    if (!ref.mounted) return;
    await _take(_read(api, join: firstWillDo));
  }

  /// Shows the answer to [read], unless the account it was asked for moved on
  /// meanwhile. No answer leaves what is shown. An account that was only
  /// confirmed meanwhile, as right after a sign-in, is the same one: whoever
  /// asked would otherwise be left with the answer from before.
  Future<void> _take(_ConfigRead read) async {
    final api = read.api;
    while (true) {
      final ownership = captureOpenWebUiCacheOwnership(
        ref,
        api: api,
        requireAuthenticated: false,
      );
      if (ownership == null) return;
      final BackendConfig? config;
      try {
        config = await read.answer;
      } catch (_) {
        return;
      }
      if (config == null) return;
      // Tag the config with the server it was fetched from so the compatibility
      // warning can ignore a globally-cached config that belongs to a different
      // server (e.g. after a server switch, or a stale config restored on a
      // cold start). See serverIncompatibleProvider.
      final settled = await _publish(
        read,
        config.copyWith(serverId: api.serverConfig.id),
        ownership,
      );
      if (settled || !_isForAccountInUse(read)) return;
    }
  }

  /// Whether who is signed in now, on the server in use, is who [read] was
  /// asked for.
  bool _isForAccountInUse(_ConfigRead read) =>
      ref.mounted &&
      read.isFor(ref.read(apiServiceProvider), _session) &&
      openWebUiSessionKey(ref.read(authTokenProvider3)) == read.session;

  Future<void> _publishing = Future.value();

  /// Saves and shows [config], the answer to [read], and takes on its
  /// transport: the one place that does, one answer after another, each once,
  /// and none older than the one shown. False when [ownership] was lost first.
  Future<bool> _publish(
    _ConfigRead read,
    BackendConfig config,
    OpenWebUiCacheOwnershipSnapshot ownership,
  ) {
    bool owned() => openWebUiCacheOwnershipIsCurrent(ref, ownership);
    bool current() => read.order >= (_shown?.order ?? 0) && owned();
    final published = _publishing.then((_) async {
      // Whoever shares a read brings its answer here.
      if (identical(_shown, read)) return true;
      if (!current()) return owned();
      _followTransportMode(ref, config, current);
      await _storage.saveLocalBackendConfig(config);
      if (!current()) return owned();
      // Persist resolved transport options based on backend config
      await _storage.saveLocalTransportOptions(
        _resolveTransportAvailability(config),
      );
      if (!current()) return owned();
      _shown = read;
      // Nobody hears of an equal answer: these are read again now and then.
      if (!state.isLoading &&
          !state.hasError &&
          const DeepCollectionEquality().equals(
            state.value?.toJson(),
            config.toJson(),
          )) {
        return true;
      }
      state = AsyncData(config);
      return true;
    });
    _publishing = published.then<void>((_) {}, onError: (Object _) {});
    return published;
  }
}

/// One read of what the server says to [session] of [api], in the [order] the
/// reads began. All who may share it share this.
final class _ConfigRead {
  const _ConfigRead(this.api, this.session, this.order, this.answer);

  final ApiService api;
  final String? session;
  final int order;
  final Future<BackendConfig?> answer;

  bool isFor(ApiService? other, String? otherSession) =>
      identical(api, other) && session == otherSession;
}

/// Takes on the transport the server requires, if it requires one, unless
/// [config] is no longer [current] when it comes to it.
void _followTransportMode(
  Ref ref,
  BackendConfig config,
  bool Function() current,
) {
  final forcedMode = config.enforcedTransportMode;
  if (forcedMode != null) {
    final settings = ref.read(appSettingsProvider);
    if (settings.socketTransportMode != forcedMode) {
      unawaited(
        Future<void>.microtask(() async {
          if (!current()) return;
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
/// could not finish: then what is left of that account's sign-in is cleared
/// (in the same hold, or by the next refresh or start), and the others go on.
/// Signing out of every account (Reset) sets its own before asking the servers
/// and wipes everything; so does what names no account.
///
/// [left] is the one account of all that. Its state is what [left] says for the
/// account in use, and follows it from one account to the next.
@Riverpod(keepAlive: true)
final class IncompleteLogoutFence extends _$IncompleteLogoutFence {
  Future<void> _writeTail = Future<void>.value();
  var _left = UnfinishedSignOuts.nobody;
  int _writeGeneration = 0;

  @override
  bool build() {
    _left = UnfinishedSignOuts.stored();
    // Not watched: a mark not written yet would be lost with a new build.
    // Weak: asking the fence never starts a read of the account, whose failure
    // a Retry would then be given.
    ref.listen(activeServerProvider, weak: true, (_, server) {
      if (!server.isLoading) publish();
    });
    return holdsInUse;
  }

  /// Whose sign-outs are unfinished. It rises as soon as one is asked for,
  /// written or not, and falls once that is written, by what was cleared.
  UnfinishedSignOuts get left => _left;

  /// Whether the account in use is held, or it isn't stored which that is.
  bool get holdsInUse =>
      _left.hold(PreferencesStore.getString(PreferenceKeys.activeServerId));

  /// Identifies whether an asynchronous completion still belongs to the most
  /// recent fence request. Older failures must not enqueue a fail-closed write
  /// over a newer checked clear that is establishing a valid session.
  int get requestGeneration => _writeGeneration;

  bool ownsRequest(int generation) => generation == _writeGeneration;

  /// Tells whether the account in use is held now.
  void publish() {
    final held = holdsInUse;
    if (state != held) state = held;
  }

  /// Everybody held, or nobody, with nothing written.
  @visibleForTesting
  void setSuppressed(bool suppressed) {
    _left = suppressed
        ? UnfinishedSignOuts.everybody
        : UnfinishedSignOuts.nobody;
    publish();
  }

  /// Sets the marker for [accounts], or for everybody. They are held from now
  /// on, whatever becomes of the write.
  Future<bool> mark({Set<String>? accounts, bool publishState = true}) =>
      restore(
        accounts == null
            ? UnfinishedSignOuts.everybody
            : UnfinishedSignOuts(accounts: accounts),
        publishState: publishState,
      );

  /// Sets the marker again: [before] a clear that did not hold, beside what is
  /// unfinished now.
  Future<bool> restore(
    UnfinishedSignOuts before, {
    bool publishState = true,
  }) {
    _writeGeneration++;
    _left = _left.and(before);
    if (publishState) publish();
    // A fail-closed write is always safe, and takes nothing away.
    return _write(() => _left, takesAway: false, canWrite: () => true);
  }

  /// Takes [cleared] from the marker, or everybody: what was theirs is gone.
  /// True once that is written. They stay held until then, and when it fails;
  /// after a newer request it is not written. A sign-in ends what names nobody
  /// too ([bySignIn]): it takes its place.
  Future<bool> retire({
    UnfinishedSignOuts cleared = UnfinishedSignOuts.everybody,
    bool bySignIn = false,
    bool publishState = true,
  }) async {
    final generation = ++_writeGeneration;
    UnfinishedSignOuts next() {
      final next = _left.without(cleared);
      return bySignIn ? UnfinishedSignOuts(accounts: next.accounts) : next;
    }

    final written = await _write(
      next,
      takesAway: true,
      // It must still own the most recent request at SharedPreferences'
      // synchronous mutation boundary.
      canWrite: () => generation == _writeGeneration,
    );
    // Not over a newer request, though its own write was done: that is reported
    // all the same, or a caller would mark over the newer clear.
    if (written && generation == _writeGeneration) {
      _left = next();
      if (publishState) publish();
    }
    return written;
  }

  Future<bool> _write(
    UnfinishedSignOuts Function() value, {
    required bool takesAway,
    required bool Function() canWrite,
  }) {
    final operation = _writeTail.then<bool>((_) async {
      if (!PreferencesStore.isReady) return false;
      final next = value();
      final accounts = next.accounts.toList();
      for (final (key, stored) in <(String, Object?)>[
        (
          PreferenceKeys.incompleteLogoutAccounts,
          accounts.isEmpty ? null : accounts,
        ),
        (PreferenceKeys.incompleteLogoutFence, next.all ? true : null),
      ]) {
        if (stored == null && !takesAway) continue;
        if (!await PreferencesStore.putCheckedIf(
          key,
          stored,
          canWrite: canWrite,
          bypassAppDataClearBarrier: true,
        )) {
          return false;
        }
      }
      return true;
    });
    // A failed write must not poison the queue: later fail-closed writes still
    // need to reach durable preferences in invocation order.
    _writeTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }
}
