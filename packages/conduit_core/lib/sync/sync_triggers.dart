import 'dart:async';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReleasesProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/tailscale_release_sync.dart';

part 'sync_triggers.g.dart';

/// Periodic foreground pull interval (RFC §7.6).
const Duration kPeriodicPullInterval = Duration(minutes: 5);

/// Pull triggers ONLY (CDT-RFC-001 §7.6). Installed by being `ref.watch`ed
/// from the startup listener block in `app_startup_providers.dart`.
///
/// The pause checkpoint lives in the chat feature (inversion step E3) to
/// avoid a core/sync -> features/chat import. Manual pull-to-refresh,
/// post-mutation, and post-stream pulls are NOT wired here — they arrive via
/// the rewritten `refreshConversationsCache` (inversion C4) and the
/// streaming seam (E2), funneling into the same debounced `requestPull`.
@Riverpod(keepAlive: true)
class SyncTriggers extends _$SyncTriggers {
  Timer? _periodic;
  StreamSubscription<AppLifecyclePhase>? _lifecycle;
  bool _isForeground = false;
  bool _startFired = false;

  /// What waited for a sign-in, the proxy's or the server's own, goes with
  /// the next client.
  bool _signInAwaited = false;
  bool _startCheckQueued = false;
  bool _postCertificationPending = false;
  Object? _startDatabase;
  Object? _startClient;

  @override
  void build() {
    // Everything below uses ref.listen/read (never watch) so the notifier is
    // not recreated and `_startFired` survives.

    // App start: fire once the first time (authenticated && db && client)
    // are all ready.
    ref.listen(isAuthenticatedProvider2, (previous, next) {
      if (!next) {
        _postCertificationPending = false;
        if (previous == true) _signInAwaited = true;
        return;
      }
      if (previous != true) {
        _requestIfReady('auth');
      }
      _maybeFireStart();
    });
    ref.listen(appDatabaseProvider, (_, _) => _queueMaybeFireStart());
    ref.listen(syncApiClientProvider, (_, _) => _queueMaybeFireStart());

    // A LibreChat account that becomes signed in pulls at once, so its Chats
    // tab fills without waiting for another trigger. The pull reaches it
    // only while it owns the tab.
    ref.listen(libreChatSyncEngineProvider, (previous, next) {
      if (next != null && !identical(previous, next)) {
        _request('librechat-signed-in');
      }
    }, fireImmediately: true);

    // LibreChat taking the Chats tab back pulls too: its engine may have been
    // signed in all along, so the listener above stays quiet, and a pull made
    // while Open WebUI owned the tab went to Open WebUI.
    ref.listen(primaryAccountKindProvider, (previous, next) {
      if (previous != null &&
          previous != next &&
          next == PrimaryAccountKind.libreChat) {
        _request('librechat-primary');
      }
    });

    // Connectivity regained: pull AND drain the outbox (the drainer resets
    // backoff on pending ops then drains — A6/A7).
    ref.listen(isOnlineProvider, (previous, next) {
      if (previous == false && next) {
        _request('online');
        _runEngineOperation(
          'drain-now',
          reason: 'online',
          run: (sync) => sync.drainNow(),
        );
      }
    });

    // A sign-in proxy lets the app through again: what waited for that goes,
    // once there is a client. A renewed sign-in there brings another one.
    ref.listen(proxySignInNeededProvider, (previous, next) {
      if (previous == null || next != null) return;
      _signInAwaited = true;
      _queueMaybeFireStart();
    });

    // A Tailscale refusal lifting (the node ready, or the saved servers read):
    // what it held is sent, as when the connection comes back (#1860).
    ref.listen(tailscaleReleasesProvider, (previous, next) {
      if (previous == null || next <= previous) return;
      unawaited(
        syncAfterTailscaleRelease(ref.read)
            .catchError((Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'engine-operation-failed',
                scope: 'sync/triggers/tailscale-ready',
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
    });

    // Active-conversation change: drain the outbox so a completion deferred
    // because a different chat was foregrounded (request_completion_runner
    // Option B) runs live the moment the user opens its chat. Plain drain (no
    // backoff reset), single-flight in the engine; a no-op when the outbox is
    // empty. Only fires for a real chat (non-null, non-temporary).
    ref.listen(activeConversationProvider, (previous, next) {
      final id = next?.id;
      if (id == null || id.isEmpty || isTemporaryChat(id)) return;
      if (previous?.id == id) return;
      _runEngineOperation(
        'drain-outbox',
        reason: 'active-conversation',
        run: (sync) => sync.drainOutbox(),
      );
    });

    // Foreground/background lifecycle + periodic timer.
    final lifecycle = ref.watch(appLifecycleProvider);
    _lifecycle = lifecycle.changes.listen((phase) {
      switch (phase) {
        case AppLifecyclePhase.resumed:
          _isForeground = true;
          _request('foreground');
          _restartPeriodicTimer();
        case AppLifecyclePhase.inactive:
          _leaveForeground();
        case AppLifecyclePhase.paused:
        case AppLifecyclePhase.detached:
        case AppLifecyclePhase.hidden:
          _leaveForeground();
          _runEngineOperation(
            'send-resting-notes',
            reason: 'background',
            run: (_) =>
                ref.read(syncEngineProvider.notifier).sendRestingNotes(),
          );
      }
    });

    // The host does NOT re-deliver the current lifecycle state to a freshly
    // added listener (flutter/flutter#73947). On a cold launch the app is
    // already resumed before this subscribes, so `resumed` never arrives and
    // the periodic timer would not start until a background/foreground
    // round-trip. Seed the initial foreground state and start the timer.
    // We do NOT replay the resumed branch here, since that would also fire a
    // redundant 'foreground' pull on top of the 'start' pull from
    // _maybeFireStart().
    if (lifecycle.current == AppLifecyclePhase.resumed) {
      _isForeground = true;
      _restartPeriodicTimer();
    }

    ref.onDispose(() {
      _cancelPeriodicTimer();
      unawaited(_lifecycle?.cancel());
      _lifecycle = null;
    });

    _maybeFireStart();
  }

  /// Requests the shared chat-and-note pull that follows account-storage
  /// certification. The request remains pending until authentication, the
  /// certified database, and its API client are all available.
  void requestPostCertificationSync() {
    final db = ref.read(appDatabaseProvider);
    final client = ref.read(syncApiClientProvider);
    if (_startFired &&
        db != null &&
        client != null &&
        identical(db, _startDatabase) &&
        identical(client, _startClient)) {
      return;
    }

    _postCertificationPending = true;
    _queueMaybeFireStart();
  }

  /// Whether it did: something may have waited for one.
  bool _drainAfterSignIn() {
    if (!_signInAwaited) return false;
    _signInAwaited = false;
    _runEngineOperation(
      'drain-now',
      reason: 'signed-in-again',
      // The engine whose changes waited, whichever account has the Chats tab.
      run: (_) => ref.read(syncEngineProvider.notifier).drainNow(),
    );
    return true;
  }

  void _maybeFireStart() {
    final db = ref.read(appDatabaseProvider);
    final client = ref.read(syncApiClientProvider);
    if (!ref.read(isAuthenticatedProvider2) || db == null || client == null) {
      return;
    }
    final drained = _drainAfterSignIn();

    final currentPairAlreadyStarted =
        _startFired &&
        identical(db, _startDatabase) &&
        identical(client, _startClient);
    if (_postCertificationPending) {
      if (currentPairAlreadyStarted) {
        _postCertificationPending = false;
        return;
      }
      if (_request('account-certified')) {
        _postCertificationPending = false;
        _recordStartedPair(db, client);
      }
      return;
    }

    if (currentPairAlreadyStarted) return;
    if (!drained && _startFired && identical(db, _startDatabase)) {
      // Another address of the same account: what waited for one goes at once,
      // not after a pull of everything there.
      _runEngineOperation(
        'drain-outbox',
        reason: 'another-client',
        run: (_) => ref.read(syncEngineProvider.notifier).drainOutbox(),
      );
    }
    if (_request('start')) {
      _recordStartedPair(db, client);
    }
  }

  void _recordStartedPair(Object database, Object client) {
    _startFired = true;
    _startDatabase = database;
    _startClient = client;
  }

  void _queueMaybeFireStart() {
    if (_startCheckQueued) return;
    _startCheckQueued = true;
    scheduleMicrotask(() {
      _startCheckQueued = false;
      if (!ref.mounted) return;
      _maybeFireStart();
    });
  }

  void _requestIfReady(String reason) {
    if (ref.read(appDatabaseProvider) == null ||
        ref.read(syncApiClientProvider) == null) {
      DebugLogger.log(
        'trigger-skipped-not-ready',
        scope: 'sync/triggers',
        data: {'reason': reason},
      );
      return;
    }
    _request(reason);
  }

  void _restartPeriodicTimer() {
    _periodic?.cancel();
    _periodic = Timer.periodic(kPeriodicPullInterval, (_) {
      if (!_isForeground) {
        DebugLogger.log('periodic-skipped-background', scope: 'sync/triggers');
        return;
      }
      if (!ref.read(isOnlineProvider)) {
        DebugLogger.log('periodic-skipped-offline', scope: 'sync/triggers');
        return;
      }
      _request('periodic');
    });
  }

  void _leaveForeground() {
    _isForeground = false;
    _cancelPeriodicTimer();
  }

  void _cancelPeriodicTimer() {
    _periodic?.cancel();
    _periodic = null;
  }

  bool _request(String reason) {
    DebugLogger.log(
      'trigger',
      scope: 'sync/triggers',
      data: {'reason': reason},
    );
    return _requestPull(reason);
  }

  bool _requestPull(String reason) {
    Future<PullResult?> pull;
    try {
      pull = ref.read(primarySyncProvider).requestPull(reason: reason);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'engine-operation-failed',
        scope: 'sync/triggers/request-pull',
        error: error,
        stackTrace: stackTrace,
        data: {'operation': 'request-pull', 'reason': reason},
      );
      return false;
    }
    unawaited(
      pull.catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'engine-operation-failed',
          scope: 'sync/triggers/request-pull',
          error: error,
          stackTrace: stackTrace,
          data: {'operation': 'request-pull', 'reason': reason},
        );
        return null;
      }),
    );
    return true;
  }

  void _runEngineOperation(
    String operation, {
    required String reason,
    required Future<void> Function(PrimarySync sync) run,
  }) {
    Future<void> future;
    try {
      future = run(ref.read(primarySyncProvider));
    } catch (error, stackTrace) {
      DebugLogger.error(
        'engine-operation-failed',
        scope: 'sync/triggers/$operation',
        error: error,
        stackTrace: stackTrace,
        data: {'operation': operation, 'reason': reason},
      );
      return;
    }
    unawaited(
      future.catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'engine-operation-failed',
          scope: 'sync/triggers/$operation',
          error: error,
          stackTrace: stackTrace,
          data: {'operation': operation, 'reason': reason},
        );
      }),
    );
  }
}
