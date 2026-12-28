part of 'app_providers.dart';

typedef SocketServiceFactory = SocketService Function({
  required ServerConfig serverConfig,
  required String authToken,
  required bool websocketOnly,
  required bool allowWebsocketUpgrade,
  required bool allowPolling,
});

final socketServiceFactoryProvider = Provider<SocketServiceFactory>((ref) {
  return ({
    required serverConfig,
    required authToken,
    required websocketOnly,
    required allowWebsocketUpgrade,
    required allowPolling,
  }) => SocketService(
    lifecycle: ref.read(appLifecycleProvider),
    serverConfig: serverConfig,
    authToken: authToken,
    websocketOnly: websocketOnly,
    allowWebsocketUpgrade: allowWebsocketUpgrade,
    allowPolling: allowPolling,
  );
});

@Riverpod(keepAlive: true)
class SocketServiceManager extends _$SocketServiceManager {
  SocketService? _service;
  ProviderSubscription<ConnectivityStatus>? _connectivitySubscription;
  String? _serviceToken;
  int _connectToken = 0;
  int _buildGeneration = 0;

  /// The current live service, available even while [build] is re-running (the
  /// async provider is briefly `loading` on every rebuild). [socketServiceProvider]
  /// falls back to this so the socket doesn't momentarily read as `null` — which
  /// would otherwise drop consumers to HTTP-only sends mid-session. Null only
  /// when there is genuinely no service (reviewer mode / no active server /
  /// disposed).
  SocketService? get currentService => _service;

  @override
  FutureOr<SocketService?> build() async {
    final buildGeneration = ++_buildGeneration;
    _registerDisposeHook(buildGeneration);
    final reviewerMode = ref.watch(reviewerModeProvider);
    final authenticated = ref.watch(isAuthenticatedProvider2);
    // A token renewed for the same session reaches the socket in place: it
    // signs in again on the connection it has ([_renewToken]).
    ref.watch(openWebUiSessionKeyProvider);
    var token = ref.read(authTokenProvider3);
    ref.listen<String?>(authTokenProvider3, (_, next) => _renewToken(next));
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    if (reviewerMode || !authenticated || token == null || token.isEmpty) {
      _disposeService();
      return null;
    }

    // A token transition may represent another user on the same server. Drop
    // the old socket synchronously, before the first await, so the provider's
    // loading fallback can never expose the prior session or its room handlers.
    if (_service != null && !sameOpenWebUiSession(_serviceToken, token)) {
      _disposeService();
    }

    final activeServerSnapshot = ref.watch(activeServerProvider);
    final immediatelyKnownServer = activeServerSnapshot.asData?.value;
    if (_service != null &&
        (immediatelyKnownServer == null ||
            _service!.serverConfig != immediatelyKnownServer)) {
      // A live socket is safe to expose during an ordinary rebuild only while
      // the active server is still provably the same. Server selection enters
      // loading before its replacement resolves, so fail closed instead of
      // letting socketServiceProvider's loading fallback expose the old host.
      _disposeService();
    }

    final server = await ref.watch(activeServerProvider.future);
    if (!_buildStillOwnsContext(
      buildGeneration: buildGeneration,
      token: token,
      authSessionEpoch: authSessionEpoch,
      server: server,
    )) {
      // AsyncNotifier ignores an obsolete build's returned state, but the
      // continuation can still execute side effects. Never let that stale
      // continuation dispose or replace the socket installed by a newer auth or
      // server generation.
      return null;
    }
    if (server == null) {
      _disposeService();
      return null;
    }
    // The same session still, but a renewal may have landed during the wait:
    // the socket takes the bearer as it is now, never the one read before.
    token = ref.read(authTokenProvider3)!;

    final transportMode = ref.watch(
      appSettingsProvider.select((settings) => settings.socketTransportMode),
    );
    final websocketOnly = transportMode == 'ws';
    final transportAvailability = ref.watch(socketTransportOptionsProvider);
    final allowWebsocketUpgrade = transportAvailability.allowWebsocketOnly;
    final allowPolling = transportAvailability.allowPolling;

    final requiresNewService =
        _service == null ||
        !sameOpenWebUiSession(_serviceToken, token) ||
        // The whole connection, not just the account: reaching the same
        // account through another route changes the URL and headers.
        _service!.serverConfig != server ||
        _service!.websocketOnly != websocketOnly ||
        _service!.allowWebsocketUpgrade != allowWebsocketUpgrade;
    if (!requiresNewService) {
      _renewToken(token);
      // Often learnt just after the socket was made (a first sign-in): it
      // keeps the connection that is up.
      _service!.allowPolling = allowPolling;
    } else {
      _disposeService();
      final service = _service = ref.read(socketServiceFactoryProvider)(
        serverConfig: server,
        authToken: token,
        websocketOnly: websocketOnly,
        allowWebsocketUpgrade: allowWebsocketUpgrade,
        allowPolling: allowPolling,
      );
      // Open WebUI asks the session that sent a chat request to run its direct
      // tools. Each call is performed for the account that owns this service.
      service.toolExecutionHandler =
          (call, {required admitted, required isActive}) {
            if (!ref.mounted || !identical(_service, service)) {
              return Future<Object?>.value(const <String, dynamic>{
                'error': 'Tool Server Not Found',
              });
            }
            return _executeDirectToolCall(
              ref,
              service,
              call,
              admitted: admitted,
              isActive: isActive,
            );
          };
      service.tetherDevicesChangedHandler = () {
        if (!ref.mounted || !identical(_service, service)) return;
        unawaited(ref.read(tetherDevicesProvider.notifier).changed());
      };
      // A function can ask to carry on in a new chat on another model, which
      // happens only once the user agrees.
      service.chatHandoffHandler =
          ({required chatId, required messageId, required data}) {
            if (!ref.mounted || !identical(_service, service)) {
              return Future.value(ChatHandoffRefusal.unsupported.reply);
            }
            return ref
                .read(chatHandoffCoordinatorProvider)
                .handle(chatId: chatId, messageId: messageId, data: data);
          };
      _serviceToken = token;
      _scheduleConnect(_service!);
    }

    // Listen to connectivity changes to proactively manage socket connection.
    // When network goes offline, we can save resources by not attempting
    // reconnections. When network comes back, we force a reconnect.
    _connectivitySubscription ??= ref.listen<ConnectivityStatus>(
      connectivityStatusProvider,
      (previous, next) {
        final service = _service;
        if (service == null) return;

        if (next == ConnectivityStatus.offline) {
          service.updateNetworkAvailability(false);
          DebugLogger.log(
            'Connectivity offline - socket transport suspended',
            scope: 'socket/provider',
          );
        } else if (previous == ConnectivityStatus.offline &&
            next == ConnectivityStatus.online) {
          // Network just came back online - force reconnect to restore socket
          DebugLogger.log(
            'Connectivity restored - forcing socket reconnect',
            scope: 'socket/provider',
          );
          service.updateNetworkAvailability(true);
        }
      },
      fireImmediately: true,
    );

    return _service;
  }

  /// Gives the live socket [token] when it renews the socket's own session.
  void _renewToken(String? token) {
    final service = _service;
    if (service == null ||
        token == null ||
        token.isEmpty ||
        token == _serviceToken ||
        !sameOpenWebUiSession(token, _serviceToken) ||
        !openWebUiTokenReplaces(_serviceToken, token)) {
      return;
    }
    _serviceToken = token;
    service.updateAuthToken(token);
  }

  void _registerDisposeHook(int buildGeneration) {
    ref.onDispose(() {
      if (buildGeneration != _buildGeneration) return;

      // Fence every continuation before releasing the currently-owned service.
      _buildGeneration++;
      _connectivitySubscription?.close();
      _connectivitySubscription = null;

      // Riverpod runs onDispose both before a rebuild and when the provider is
      // destroyed. Let a replacement build retain a same-context socket, but
      // release it once the notifier is genuinely unmounted.
      scheduleMicrotask(() {
        if (!ref.mounted) {
          _disposeService();
        }
      });
    });
  }

  bool _buildStillOwnsContext({
    required int buildGeneration,
    required String token,
    required Object authSessionEpoch,
    required ServerConfig? server,
  }) {
    if (!ref.mounted || buildGeneration != _buildGeneration) return false;
    if (ref.read(reviewerModeProvider) ||
        !ref.read(isAuthenticatedProvider2) ||
        !sameOpenWebUiSession(ref.read(authTokenProvider3), token) ||
        !identical(
          ref.read(openWebUiAuthSessionEpochProvider),
          authSessionEpoch,
        )) {
      return false;
    }
    final currentServer = ref.read(activeServerProvider).asData;
    return currentServer != null && currentServer.value == server;
  }

  void _scheduleConnect(SocketService service) {
    final token = ++_connectToken;
    ref.read(postFrameSchedulerProvider).runAfterCurrentFrame(() {
      if (!ref.mounted) return;
      if (_connectToken != token) return;
      if (!identical(_service, service)) return;
      service.connectBestEffort(reason: 'provider-post-frame');
    });
  }

  void _disposeService() {
    _connectToken++;
    _serviceToken = null;
    if (_service == null) return;
    _service!.toolExecutionHandler = null;
    _service!.chatHandoffHandler = null;
    _service!.tetherDevicesChangedHandler = null;
    try {
      _service!.dispose();
    } catch (_) {}
    _service = null;
  }
}

/// Performs the `execute:tool` call [raw] for the account that owns [socket].
///
/// The call is [admitted] to the connections the chat request it belongs to
/// sent, nothing else. The account is fixed when the call arrives: its API,
/// auth snapshot and ownership claim are captured before anything is awaited,
/// the connection's own settings are read under that snapshot, and the call is
/// dropped for an error if anything that allowed it has changed by the time it
/// would act: the account, the call itself ([isActive] turns false when it
/// timed out or lost its connection) or the account's right to use personal
/// connections, which is read from the server's current policy each time, not
/// from the Advanced preference. Always completes with a reply for the server
/// to be answered with; never throws.
Future<Object?> _executeDirectToolCall(
  Ref ref,
  SocketService socket,
  Map<String, dynamic> raw, {
  required List<PersonalToolAdmission> admitted,
  required bool Function() isActive,
}) async {
  const notFound = <String, dynamic>{'error': 'Tool Server Not Found'};
  try {
    final api = ref.read(apiServiceProvider);
    if (api == null || api.serverConfig.id != socket.serverConfig.id) {
      return notFound;
    }
    final ownership = captureOpenWebUiCacheOwnership(ref, api: api);
    if (ownership == null) return notFound;
    final authSnapshot = api.captureAuthSnapshot();

    // Why the call may no longer run, or null. Asked before each step that
    // reads or sends something, including after every await.
    String? blockedReason() {
      if (!isActive() ||
          !ref.mounted ||
          !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
        return 'The account changed before the tool ran.';
      }
      if (!ref.read(personalConnectionsAccessProvider).available) {
        return 'This account cannot use personal tool servers.';
      }
      return null;
    }

    List<Object?> refused(String reason) => <Object?>[
      <String, dynamic>{'error': reason},
      null,
    ];

    final call = PersonalToolCall.fromEvent(raw);
    if (call == null) return notFound;

    var blocked = blockedReason();
    if (blocked != null) return refused(blocked);
    final settings = await api.getUserSettings(authSnapshot: authSnapshot);
    blocked = blockedReason();
    if (blocked != null) return refused(blocked);

    final reply = await executePersonalToolCall(
      call,
      settings: settings,
      admitted: admitted,
      blockedReason: blockedReason,
    );
    blocked = blockedReason();
    return blocked == null ? reply : refused(blocked);
  } catch (error) {
    DebugLogger.error(
      'direct-tool-call-failed',
      scope: 'integrations',
      error: error,
    );
    return const <Object?>[
      <String, dynamic>{'error': 'The tool call failed.'},
      null,
    ];
  }
}

final socketServiceProvider = Provider<SocketService?>((ref) {
  final asyncService = ref.watch(socketServiceManagerProvider);
  // While the manager re-runs its async `build` (on any watched-dependency
  // change), it is briefly `loading`; don't collapse the live socket to `null`
  // then — that churns consumers and forces HTTP-only sends. Fall back to the
  // manager's current service during loading/error; it's only truly null when
  // there is no active server / reviewer mode / it was disposed.
  return asyncService.maybeWhen(
    data: (service) => service,
    orElse: () =>
        ref.read(socketServiceManagerProvider.notifier).currentService,
  );
});

// Attachment upload queue — one instance per active server.
//
// Constructs the queue and kicks off its (async) initialization against the
// active server's API + Drift table. Consumers `await queue.ready` before
// enqueueing so an upload never races the load; `ready` is owned by the queue
// instance, so — unlike a `FutureProvider.future` — awaiting it cannot hang if
// this provider rebuilds mid-initialization. The provider is also gated on the
// authenticated state: logout flips `isAuthenticatedProvider2` false before its
// first await, disposing the previous queue immediately even though the active
// server (and ApiService object) is deliberately preserved. On server switch or
// logout, `ref.onDispose` cancels in-flight uploads and closes the stream so
// awaiting upload completers resolve via `onDone`. Null while unauthenticated,
// in reviewer mode, when there is no active server, or until that server's
// durable database is available.
final attachmentUploadQueueProvider = Provider<AttachmentUploadQueue?>((ref) {
  if (!ref.watch(isAuthenticatedProvider2)) return null;
  final api = ref.watch(apiServiceProvider);
  if (api == null) return null;
  // Database opening can be temporarily deferred on iOS (for example while
  // protected data is unavailable). Stay null and rebuild reactively instead
  // of publishing an apparently-ready queue that skipped durable rows forever.
  final database = ref.watch(appDatabaseProvider);
  if (database == null) return null;

  final queue = AttachmentUploadQueue();
  ref.onDispose(queue.dispose);
  // Readiness is exposed via `queue.ready`, awaited by callers. Attach an
  // immediate error-consuming branch so a Drift load failure cannot surface as
  // an uncaught fire-and-forget error; `queue.ready` retains the ORIGINAL
  // future and still rejects, aborting the upload before enqueue.
  final initialization = queue.initialize(
    onUpload: (filePath, fileName, {cancelToken}) =>
        api.uploadFile(filePath, fileName, cancelToken: cancelToken),
    database: () => database,
    inDrafts: () async => {
      for (final payload in await database.composerItemsDao.everyPayload())
        ...StoredComposerItem.fileNames(payload),
    },
    isHeld: (path) =>
        ref
            .read(draftBoxesProvider)
            .held<FileUploadState>()
            .any((file) => file.file.path == path) ||
        ref
            .read(queuedDraftAttachmentsProvider)
            .any((held) => held.upload.file.path == path),
  );
  unawaited(initialization.catchError((Object _, StackTrace _) {}));
  return queue;
});

// Auth providers
// Auth token integration with API service - using unified auth system
final apiTokenUpdaterProvider = Provider<void>((ref) {
  // A client is made, with its token, before the sign-in that brings it is
  // announced ([authTokenProvider3]): only one that ended takes it away.
  void syncToken(ApiService? api, {bool ended = false}) {
    if (api == null) return;
    final token = ended
        ? null
        : ref
              .read(apiAuthTokenMirrorProvider.notifier)
              .tokenFor(api.serverConfig.id);
    api.updateAuthToken(token);
    DebugLogger.auth(
      'token-updated',
      scope: 'auth/api',
      data: {'length': token?.length ?? 0},
    );
  }

  syncToken(ref.read(apiServiceProvider));

  ref.listen<ApiService?>(apiServiceProvider, (previous, next) {
    syncToken(next);
  });

  ref.listen<String?>(authTokenProvider3, (previous, next) {
    syncToken(
      ref.read(apiServiceProvider),
      ended: next == null || next.isEmpty,
    );
  });
});
