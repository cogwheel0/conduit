import 'dart:async';
import 'dart:io';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_node_watch.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_storage.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

final tailscaleStorageProvider = Provider<TailscaleStorage>(
  (ref) => TailscaleStorage(secureStorage: ref.watch(secureStorageProvider)),
);

final tailscaleRouterProvider = Provider<TailscaleRouter>(
  (ref) => TailscaleRouter.instance,
);

/// Whether inbuilt Tailscale is on and its node's proxy is ready; its
/// turning true is one of the [tailscaleReleasesProvider] moments.
final tailscaleReadyProvider = Provider<bool>(
  (ref) => ref.watch(
    tailscaleControllerProvider.select(
      (snapshot) => snapshot.config.enabled && snapshot.status.hasProxyReady,
    ),
  ),
);

/// Counts the moments a request refused before may go again: inbuilt
/// Tailscale becoming ready or turned off (#1860), or getting a route to a
/// server set to Always it had none to, or a server that turned this device
/// away letting it in. What waits on a server
/// coming back listens for it to go up: it probes again, sends what the
/// outbox held for it and pulls.
final tailscaleReleasesProvider = NotifierProvider<TailscaleReleases, int>(
  TailscaleReleases.new,
);

class TailscaleReleases extends Notifier<int> {
  @override
  int build() {
    ref.listen<bool>(tailscaleReadyProvider, (previous, next) {
      if (previous == false && next) state++;
    });
    final router = ref.watch(tailscaleRouterProvider);
    var switchOn = router.config.enabled;
    var withoutRoute = router.hostsWithoutRoute;
    var notAllowed = router.originsNotAllowed;
    final changes = router.changes.listen((_) {
      // Turned off: a tailnet address set to Automatic is the system
      // Tailscale app's to carry now.
      final turnedOff = switchOn && !router.config.enabled;
      switchOn = router.config.enabled;
      final hadNoRoute = withoutRoute;
      withoutRoute = router.hostsWithoutRoute;
      final reached = hadNoRoute.any((host) => !withoutRoute.contains(host));
      final wasNotAllowed = notAllowed;
      notAllowed = router.originsNotAllowed;
      final letIn = wasNotAllowed.any((it) => !notAllowed.contains(it));
      if (turnedOff || reached || letIn) state++;
    });
    ref.onDispose(changes.cancel);
    return 0;
  }
}

/// Optional directory for ephemeral `tsnet` cache/sockets. Durable node keys
/// always live in [TailscaleStorage] (platform secure storage).
final tailscaleCacheDirProvider = Provider<Future<String?> Function()>(
  (ref) =>
      () async => null,
);

/// Whether something listens on a port of this device.
final tailscaleProxyAnswersProvider = Provider<Future<bool> Function(int port)>(
  (ref) => loopbackPortAnswers,
);

/// Bumped after each successful Tailscale Sign Out & Reset so open settings
/// windows discard pending auth-key drafts even when no key was saved.
final tailscaleResetEpochProvider = NotifierProvider<_TailscaleResetEpoch, int>(
  _TailscaleResetEpoch.new,
);

final class _TailscaleResetEpoch extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

/// Manages Conduit's embedded Tailscale (`tsnet`) configuration, lifecycle,
/// peer discovery, and synchronization with [TailscaleRouter].
final tailscaleControllerProvider =
    NotifierProvider<TailscaleController, TailscaleSnapshot>(
      TailscaleController.new,
    );

class TailscaleController extends Notifier<TailscaleSnapshot> {
  StreamSubscription<TailscaleRuntimeEvent>? _eventSub;
  Future<void>? _bootstrapFuture;
  bool _disposed = false;

  /// Starts, stops and sign-outs run one at a time: each waits on storage
  /// before it reaches the node, and one that overtook another would leave
  /// the node in the state the earlier one asked for.
  Future<void> _lifecycle = Future<void>.value();

  /// Bumped whenever a node is started or stopped, so a refresh that answers
  /// for an earlier node is dropped.
  int _nodeGeneration = 0;

  /// Bumped on each status the node reports, so a refresh that answers
  /// after a newer one is dropped.
  int _statusEvents = 0;

  /// From [stopForWipe] until the wipe is done or called off: nothing starts
  /// the node, whose keys the wipe is removing.
  bool _heldForWipe = false;

  /// How long a node that is to be started anew has to stop. One whose sockets
  /// the system took can take minutes, and is left to it.
  static const _stopLimit = Duration(seconds: 2);

  late TailscaleNodeWatch _watch;

  Future<void> _serialized(Future<void> Function() change) {
    final run = _lifecycle.then((_) => change());
    _lifecycle = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  @override
  TailscaleSnapshot build() {
    _disposed = false;
    final runtime = ref.watch(tailscaleRuntimePortProvider);

    final router = ref.read(tailscaleRouterProvider);
    final watch = _watch = TailscaleNodeWatch(
      port: () => !_heldForWipe && state.config.enabled &&
              state.status.hasProxyReady
          ? state.status.proxyPort
          : null,
      failed: () =>
          !_heldForWipe && state.config.enabled &&
          state.status.state == TailscaleConnectionState.error,
      answers: ref.watch(tailscaleProxyAnswersProvider),
      restart: _startAnew,
      rebind: runtime.rebind,
    );
    final phases = ref.watch(appLifecycleProvider).changes.listen((phase) {
      if (phase == AppLifecyclePhase.resumed) {
        lookAtNode();
      } else if (phase.isBackground) {
        watch.leftFront();
      }
    });
    ref.onDispose(() {
      phases.cancel();
      watch.close();
      if (identical(router.nodeWatch, watch)) router.nodeWatch = null;
    });

    _eventSub?.cancel();
    _eventSub = runtime.events.listen(_handleRuntimeEvent);
    ref
        .read(tailscaleRouterProvider)
        .attachNode(
          askNode: runtime.routeTo,
          tellTailnetOnly: runtime.setTailnetOnlyHosts,
          watch: watch,
        );

    ref.onDispose(() {
      _disposed = true;
      _eventSub?.cancel();
      _eventSub = null;
    });

    final initialStatus = runtime.isAvailable
        ? const TailscaleStatus()
        : const TailscaleStatus.unavailable();

    return TailscaleSnapshot(
      config: const TailscaleConfig(),
      status: initialStatus,
      initialized: false,
    );
  }

  /// Loads persisted Tailscale config from storage and auto-connects if enabled.
  Future<void> bootstrap() {
    final running = _bootstrapFuture;
    if (running != null) return running;
    final run = _runBootstrap();
    _bootstrapFuture = run;
    // A failed read is not kept: the next call tries again.
    run.catchError((Object _) {
      if (identical(_bootstrapFuture, run)) _bootstrapFuture = null;
    });
    return run;
  }

  Future<void> _runBootstrap() async {
    final storage = ref.read(tailscaleStorageProvider);
    final runtime = ref.read(tailscaleRuntimePortProvider);
    final config = await storage.readConfig();
    if (_disposed) return;

    final status = runtime.isAvailable
        ? state.status
        : const TailscaleStatus.unavailable();
    _setSnapshot(
      state.copyWith(config: config, status: status, initialized: true),
    );

    if (config.enabled && runtime.isAvailable) {
      await _serialized(() async {
        if (state.config.enabled) await _startNode(state.config);
      });
    }
  }

  /// Updates persisted settings. If connection parameters changed while enabled,
  /// restarts the node cleanly.
  Future<void> updateConfig({
    bool? enabled,
    String? controlUrl,
    String? hostname,
    String? authKey,
    bool clearAuthKey = false,
  }) async {
    await bootstrap();
    await _serialized(
      () => _updateConfig(
        enabled: enabled,
        controlUrl: controlUrl,
        hostname: hostname,
        authKey: authKey,
        clearAuthKey: clearAuthKey,
      ),
    );
  }

  Future<void> _updateConfig({
    required bool? enabled,
    required String? controlUrl,
    required String? hostname,
    required String? authKey,
    required bool clearAuthKey,
  }) async {
    // The wipe is emptying storage: a key saved now would outlive it.
    if (_heldForWipe) {
      throw StateError(
        'Tailscale settings cannot change while app data is cleared.',
      );
    }
    final storage = ref.read(tailscaleStorageProvider);
    final previous = state.config;

    var hasAuthKey = previous.hasAuthKey;
    var authKeyChanged = false;
    if (clearAuthKey) {
      await storage.saveAuthKey(null);
      hasAuthKey = false;
      authKeyChanged = true;
    } else if (authKey != null) {
      final trimmed = authKey.trim();
      await storage.saveAuthKey(trimmed);
      hasAuthKey = trimmed.isNotEmpty;
      authKeyChanged = true;
    }

    final next = previous.copyWith(
      enabled: enabled ?? previous.enabled,
      controlUrl: controlUrl != null ? controlUrl.trim() : previous.controlUrl,
      hostname: hostname != null ? hostname.trim() : previous.hostname,
      hasAuthKey: hasAuthKey,
    );
    try {
      await storage.saveConfig(next);
    } catch (_) {
      if (!_disposed) {
        // Off is saved first: once it has landed, this process turns off
        // with it, though the rest of the save was refused. A key saved or
        // cleared before the refusal stays so.
        final turnedOff =
            previous.enabled && !next.enabled && !storage.savedEnabled;
        _setSnapshot(
          state.copyWith(
            config: previous.copyWith(
              enabled: previous.enabled && !turnedOff,
              hasAuthKey: hasAuthKey,
              hasSavedNode: state.config.hasSavedNode,
            ),
            // While it is off, only a sign-out leaves an error.
            status: turnedOff
                ? state.status.copyWith(clearErrorMessage: true)
                : null,
          ),
        );
        if (turnedOff) await _stopNode();
      }
      rethrow;
    }
    if (_disposed) return;

    final needsRestart =
        next.controlUrl != previous.controlUrl ||
        next.hostname != previous.hostname ||
        authKeyChanged;

    // A node state write while saving may have changed whether keys are saved.
    _setSnapshot(
      state.copyWith(
        config: next.copyWith(hasSavedNode: state.config.hasSavedNode),
        // As above.
        status: previous.enabled && !next.enabled
            ? state.status.copyWith(clearErrorMessage: true)
            : null,
      ),
    );

    if (!next.enabled) {
      if (previous.enabled ||
          state.status.state != TailscaleConnectionState.disabled) {
        await _stopNode();
      }
      return;
    }

    if (!previous.enabled ||
        needsRestart ||
        state.status.state == TailscaleConnectionState.disabled ||
        state.status.state == TailscaleConnectionState.error) {
      await _startNode(next);
    }
  }

  Future<void> connect() => updateConfig(enabled: true);

  Future<void> disconnect() => updateConfig(enabled: false);

  /// Logs out of the tailnet, clears stored node identity/keys, and disables
  /// inbuilt Tailscale.
  Future<void> logout() async {
    await bootstrap();
    await _serialized(_logout);
  }

  Future<void> _logout() async {
    final runtime = ref.read(tailscaleRuntimePortProvider);
    final storage = ref.read(tailscaleStorageProvider);
    // Off lands before anything of the node goes: a launch that still read
    // On would start a new device with nothing to sign it in.
    await storage.saveEnabled(false);
    _nodeGeneration++;
    final nodeRunning = switch (state.status.state) {
      TailscaleConnectionState.starting ||
      TailscaleConnectionState.needsLogin ||
      TailscaleConnectionState.connecting ||
      TailscaleConnectionState.connected => true,
      _ => false,
    };

    _setSnapshot(
      state.copyWith(
        status: state.status.copyWith(
          state: TailscaleConnectionState.stopping,
          clearErrorMessage: true,
        ),
      ),
    );

    String? tailnetError;
    if (!nodeRunning && runtime.isAvailable) {
      // A stopped node cannot tell the tailnet it is leaving, so it starts on
      // its saved keys first; with none saved there is nothing to remove.
      var saved = const <String, String>{};
      try {
        saved = await storage.readStateStore();
      } catch (error) {
        // Unread, any saved keys stay registered with the tailnet.
        tailnetError = error.toString();
      }
      if (saved.isNotEmpty) {
        await _startNode(state.config);
        if (state.status.state == TailscaleConnectionState.error) {
          tailnetError = state.status.errorMessage;
        }
      }
    }

    try {
      await runtime.logout();
    } catch (error) {
      DebugLogger.warning(
        'logout-failed',
        scope: 'tailscale/controller',
        data: {'error': error.toString()},
      );
      tailnetError = error is StateError ? error.message : error.toString();
      await runtime.stop();
    }

    var nodeCleared = false;
    try {
      await storage.clearStateStore();
      nodeCleared = true;
      await storage.saveAuthKey(null);
    } catch (error) {
      // The node is stopped and Off is saved, but a key may still be stored:
      // Sign out stays, and signing out again tries the removal again.
      if (_disposed) return;
      _setSnapshot(
        state.copyWith(
          config: state.config.copyWith(
            enabled: false,
            hasSavedNode: state.config.hasSavedNode && !nodeCleared,
          ),
          status: const TailscaleStatus().copyWith(
            state: TailscaleConnectionState.error,
            errorMessage: error.toString(),
          ),
        ),
      );
      return;
    }
    if (_disposed) return;
    ref.read(tailscaleResetEpochProvider.notifier).bump();
    final nextConfig = state.config.copyWith(
      enabled: false,
      hasAuthKey: false,
      hasSavedNode: false,
    );

    final stopped = runtime.isAvailable
        ? const TailscaleStatus()
        : const TailscaleStatus.unavailable();
    // The local reset is done either way; a tailnet that was not told stays
    // on screen, since the device may still be listed there.
    _setSnapshot(
      state.copyWith(
        config: nextConfig,
        status: tailnetError == null
            ? stopped
            : stopped.copyWith(errorMessage: tailnetError),
      ),
    );
  }

  /// Before the app wipes all its data: the node stops and its pending state
  /// writes land, so none writes node keys back into the emptied storage.
  Future<void> stopForWipe() async {
    await bootstrap();
    await _serialized(() async {
      _heldForWipe = true;
      _nodeGeneration++;
      await ref.read(tailscaleRuntimePortProvider).stop();
      await ref.read(tailscaleStorageProvider).settled();
    });
  }

  /// After the wipe: nothing saved remains, so Tailscale starts over off.
  void resetAfterWipe() {
    _heldForWipe = false;
    if (_disposed) return;
    ref.read(tailscaleStorageProvider).forgetCache();
    final runtime = ref.read(tailscaleRuntimePortProvider);
    _setSnapshot(
      TailscaleSnapshot(
        config: const TailscaleConfig(),
        status: runtime.isAvailable
            ? const TailscaleStatus()
            : const TailscaleStatus.unavailable(),
        initialized: true,
      ),
    );
  }

  /// When the wipe did not happen after all: a node that was on starts again.
  Future<void> resumeAfterSkippedWipe() => _serialized(() async {
    _heldForWipe = false;
    if (!_disposed && state.config.enabled) await _startNode(state.config);
  });

  /// The app is in use again, or the computer woke: looks whether the node's
  /// proxy is still there, whatever became of the tries before.
  void lookAtNode() => _watch.cameToFront();

  /// Requests a fresh status & peer snapshot from the native `tsnet` node.
  Future<TailscaleStatus> refreshStatus() async {
    await bootstrap();
    final runtime = ref.read(tailscaleRuntimePortProvider);
    if (!runtime.isAvailable) {
      return const TailscaleStatus.unavailable();
    }
    // A node that failed to start has no status to read: Retry starts it.
    if (state.config.enabled &&
        state.status.state == TailscaleConnectionState.error) {
      await _serialized(() async {
        if (state.config.enabled &&
            state.status.state == TailscaleConnectionState.error) {
          await _startNode(state.config);
        }
      });
      return state.status;
    }
    final generation = _nodeGeneration;
    final events = _statusEvents;
    final refreshed = await runtime.refreshStatus();
    if (refreshed != null &&
        !_disposed &&
        generation == _nodeGeneration &&
        events == _statusEvents) {
      _setSnapshot(state.copyWith(status: refreshed));
      return refreshed;
    }
    return state.status;
  }

  /// Starts the node anew, its proxy being gone. Says at once that it is
  /// starting, so that requests wait for it, and which hosts need it stays as
  /// it was.
  Future<void> _startAnew() {
    DebugLogger.warning('proxy-gone-restarting', scope: 'tailscale/controller');
    final generation = ++_nodeGeneration;
    _setSnapshot(
      state.copyWith(
        status: state.status.copyWith(
          state: TailscaleConnectionState.starting,
          proxyPort: 0,
          clearProxyCredentials: true,
          clearErrorMessage: true,
        ),
      ),
    );
    ref.read(tailscaleRouterProvider).endThroughNode();
    return _serialized(() async {
      // Turned off, or started by somebody else, meanwhile.
      if (generation != _nodeGeneration || !state.config.enabled) return;
      await _startNode(state.config, stopLimit: _stopLimit);
    });
  }

  Future<void> _startNode(TailscaleConfig config, {Duration? stopLimit}) async {
    if (_heldForWipe) return;
    if (stopLimit == null) _watch.startedElsewhere();
    final runtime = ref.read(tailscaleRuntimePortProvider);
    if (!runtime.isAvailable) {
      _setSnapshot(state.copyWith(status: const TailscaleStatus.unavailable()));
      return;
    }

    _nodeGeneration++;
    final storage = ref.read(tailscaleStorageProvider);
    // Its proxy goes before the node does, so no request picks it as it
    // closes.
    _setSnapshot(
      state.copyWith(
        status: state.status.copyWith(
          proxyPort: 0,
          clearProxyCredentials: true,
        ),
      ),
    );
    // The node being replaced may still be saving keys: stop it and let its
    // writes land before reading the state the new one starts from.
    final stopped = runtime.stop();
    await (stopLimit == null
        ? stopped
        : stopped.timeout(stopLimit, onTimeout: () {}));
    await storage.settled();
    final Map<String, String> initialState;
    final String authKey;
    final String cacheDir;
    try {
      // Starting on an empty state would register a new device and overwrite
      // the saved one, so an unreadable state stops the start.
      initialState = await storage.readStateStore();
      authKey = await storage.readAuthKey() ?? '';
      cacheDir = await ref.read(tailscaleCacheDirProvider)() ?? '';
    } catch (error) {
      if (_disposed) return;
      _setSnapshot(
        state.copyWith(
          status: state.status.copyWith(
            state: TailscaleConnectionState.error,
            errorMessage: error.toString(),
          ),
        ),
      );
      return;
    }
    if (_disposed) return;

    final hostname = config.hostname.trim().isNotEmpty
        ? config.hostname.trim()
        : _defaultNodeHostname();

    _setSnapshot(
      state.copyWith(
        status: state.status.copyWith(
          state: TailscaleConnectionState.starting,
          clearErrorMessage: true,
        ),
      ),
    );

    try {
      await runtime.start(
        TailscaleStartParams(
          hostname: hostname,
          controlUrl: config.controlUrl.trim(),
          authKey: authKey,
          cacheDir: cacheDir,
          initialState: initialState,
        ),
      );
    } catch (error) {
      DebugLogger.error(
        'start-failed',
        scope: 'tailscale/controller',
        error: error,
      );
      if (_disposed) return;
      _setSnapshot(
        state.copyWith(
          status: state.status.copyWith(
            state: TailscaleConnectionState.error,
            errorMessage: error.toString(),
            proxyPort: 0,
            clearProxyCredentials: true,
          ),
        ),
      );
    }
  }

  Future<void> _stopNode() async {
    _nodeGeneration++;
    _watch.startedElsewhere();
    final runtime = ref.read(tailscaleRuntimePortProvider);
    _setSnapshot(
      state.copyWith(
        status: state.status.copyWith(
          state: TailscaleConnectionState.stopping,
          proxyPort: 0,
          clearProxyCredentials: true,
          clearAuthUrl: true,
          clearErrorMessage: true,
        ),
      ),
    );
    await runtime.stop();
    if (_disposed) return;
    _setSnapshot(
      state.copyWith(
        status: runtime.isAvailable
            ? const TailscaleStatus()
            : const TailscaleStatus.unavailable(),
      ),
    );
  }

  void _handleRuntimeEvent(TailscaleRuntimeEvent event) {
    if (_disposed) return;
    final storage = ref.read(tailscaleStorageProvider);
    switch (event) {
      case TailscaleStatusRuntimeEvent(:final status):
        _statusEvents++;
        // Ignore stale stopped events if we are already disabled.
        final nextStatus =
            !state.config.enabled &&
                status.state == TailscaleConnectionState.disabled
            ? const TailscaleStatus()
            : status;
        _setSnapshot(state.copyWith(status: nextStatus));
      // Failures are logged by the storage queue.
      case TailscaleStateWriteEvent(:final key, :final valueBase64):
        storage.writeStateEntry(key, valueBase64).ignore();
        if (valueBase64.isNotEmpty && !state.config.hasSavedNode) {
          _setSnapshot(
            state.copyWith(config: state.config.copyWith(hasSavedNode: true)),
          );
        }
      case TailscaleReboundEvent(:final reason, :final done, :final took):
        DebugLogger.log(
          done ? 'node-rebound' : 'node-not-rebound',
          scope: 'tailscale/controller',
          data: {'reason': reason, 'ms': took.inMilliseconds},
        );
      // Sign-out reports the keys gone once storage has removed them.
      case TailscaleStateClearEvent():
        storage.clearStateStore().ignore();
    }
  }

  /// [next] with the tailnet as this one knows it, while Tailscale is on and
  /// not connected: a node that starts names none of its devices yet, and one
  /// nobody knows would be reached over the ordinary network meanwhile.
  TailscaleSnapshot _keepingTailnet(TailscaleSnapshot next) {
    final status = next.status;
    final known = stateOrNull?.status;
    if (known == null ||
        !next.config.enabled ||
        status.state == TailscaleConnectionState.connected) {
      return next;
    }
    return next.copyWith(
      status: status.copyWith(
        magicDnsSuffix: status.magicDnsSuffix ?? known.magicDnsSuffix,
        peers: status.peers.isEmpty ? known.peers : null,
      ),
    );
  }

  /// The one way a snapshot becomes the state, whoever brings it.
  void _setSnapshot(TailscaleSnapshot brought) {
    final next = _keepingTailnet(brought);
    if (next.status.state != stateOrNull?.status.state) {
      DebugLogger.log(
        'node-${next.status.state.name}',
        scope: 'tailscale/controller',
      );
    }
    state = next;
    ref
        .read(tailscaleRouterProvider)
        .updateState(
          config: next.config,
          status: next.status,
          configLoaded: next.initialized,
        );
    _watch.nodeChanged();
  }

  static String _defaultNodeHostname() {
    if (Platform.isIOS) return 'conduit-ios';
    if (Platform.isAndroid) return 'conduit-android';
    if (Platform.isMacOS) return 'conduit-macos';
    return 'conduit';
  }
}
