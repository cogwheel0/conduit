import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesRunRegistryProvider;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushClockProvider;
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:conduit_core/features/push/services/push_settings_store.dart';

/// An update of a server's push plugin that did not finish: Conduit tried
/// [version] while [installed] kept running. A [refused] one (Hermes
/// blocked it or asked for consent) is not tried again by itself. [server]
/// is a hash of the connection's server and profile, when it has one: a
/// connection moved elsewhere starts afresh.
final class PushPluginUpdateFailure {
  const PushPluginUpdateFailure({
    required this.version,
    required this.installed,
    this.refused = false,
    this.server,
  });

  final String version;
  final String? installed;
  final bool refused;
  final String? server;

  Map<String, Object?> toJson() => {
    'version': version,
    'installed': ?installed,
    if (refused) 'refused': true,
    'server': ?server,
  };

  static PushPluginUpdateFailure? fromJson(Object? json) {
    if (json is! Map || json['version'] is! String) return null;
    final installed = json['installed'];
    final server = json['server'];
    return PushPluginUpdateFailure(
      version: json['version'] as String,
      installed: installed is String ? installed : null,
      refused: json['refused'] == true,
      server: server is String ? server : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PushPluginUpdateFailure &&
      other.version == version &&
      other.installed == installed &&
      other.refused == refused &&
      other.server == server;

  @override
  int get hashCode => Object.hash(version, installed, refused, server);
}

/// Why Conduit leaves a server's plugin as it is this time.
enum PushPluginUpdateSkip {
  /// Automatic updates are off.
  switchedOff,

  /// This account can't replace it (not an Open WebUI admin; a Hermes
  /// connection the app only gives a command for).
  notUpdatable,

  /// Not strictly older than the one this app carries: equal, newer,
  /// missing or unparseable.
  notOlder,

  /// Hermes refused this version once (a blocked scan, a consent request):
  /// only the user's own update tries it again.
  refused,

  /// Tried in this app run less than a day ago.
  triedRecently,

  /// A Hermes turn of this app is running, or a watch is out on this
  /// connection: the update restarts the gateway, which would lose that
  /// reply's push.
  busy,
}

/// Whether Conduit updates a server's plugin by itself now: null for yes,
/// else why not. [lastAttempt] is this app run's last try of [carried] for
/// this account; [failure] the stored one that did not finish.
PushPluginUpdateSkip? pushPluginUpdateSkip({
  required bool automatic,
  required bool updatable,
  required String? installed,
  required String? carried,
  required bool busy,
  required DateTime now,
  PushPluginUpdateFailure? failure,
  DateTime? lastAttempt,
  Duration retryAfter = const Duration(days: 1),
}) {
  if (!automatic) return PushPluginUpdateSkip.switchedOff;
  if (!updatable) return PushPluginUpdateSkip.notUpdatable;
  if (!pushPluginOlder(installed, carried)) {
    return PushPluginUpdateSkip.notOlder;
  }
  if (failure != null && failure.version == carried && failure.refused) {
    return PushPluginUpdateSkip.refused;
  }
  if (lastAttempt != null && now.difference(lastAttempt) < retryAfter) {
    return PushPluginUpdateSkip.triedRecently;
  }
  if (busy) return PushPluginUpdateSkip.busy;
  return null;
}

/// What push settings show about plugin updates.
final class PushPluginUpdateState {
  const PushPluginUpdateState({
    required this.automatic,
    this.updatedTo = const {},
    this.failures = const {},
  });

  /// Whether Conduit updates plugins by itself (the push settings switch).
  final bool automatic;

  /// Per scope, the version Conduit updated the plugin to in this app run.
  final Map<String, String> updatedTo;

  /// Per scope, the update that did not finish.
  final Map<String, PushPluginUpdateFailure> failures;

  PushPluginUpdateState copyWith({
    bool? automatic,
    Map<String, String>? updatedTo,
    Map<String, PushPluginUpdateFailure>? failures,
  }) => PushPluginUpdateState(
    automatic: automatic ?? this.automatic,
    updatedTo: updatedTo ?? this.updatedTo,
    failures: failures ?? this.failures,
  );
}

/// Updates the push plugin on the servers of accounts with push on, during
/// their setup, and remembers how that went for push settings.
final class PushPluginUpdates extends Notifier<PushPluginUpdateState> {
  static const PushSettingsStore _settings = PushSettingsStore();

  /// This app run's last try per `<scope>|<version>`.
  final Map<String, DateTime> _attempts = {};

  @override
  PushPluginUpdateState build() => PushPluginUpdateState(
    automatic: _settings.autoUpdatePlugins,
    failures: {
      for (final MapEntry(:key, :value)
          in _settings.pluginUpdateFailures().entries)
        key: ?PushPluginUpdateFailure.fromJson(value),
    },
  );

  /// Turns automatic updates on or off for every account.
  Future<void> setAutomatic(bool value) async {
    await _settings.setAutoUpdatePlugins(value);
    state = state.copyWith(automatic: value);
  }

  /// Whether [scope] has an update that did not finish and was not tried in
  /// this app run: its next setup tries it, even with push working.
  bool owesRetry(String scope) {
    final failure = state.failures[scope];
    return state.automatic &&
        failure != null &&
        !failure.refused &&
        !_attempts.keys.any((key) => key.startsWith('$scope|'));
  }

  /// [target]'s probe through [backend], after updating its plugin first
  /// when [pushPluginUpdateSkip] allows: the probe then says what runs
  /// after. Runs inside the target's setup, under its scope lock;
  /// [checkpoint] throws once a removal or sign-out overtook the setup.
  ///
  /// An update counts only once the server confirms the new version. A
  /// probe after it that fails (a Hermes gateway restarting) does not fail
  /// the setup: it goes on with what is known to run.
  Future<PushProbe> probe(
    PushTarget target,
    PushBackend backend,
    void Function() checkpoint,
  ) async {
    final probe = await backend.probe();
    checkpoint();
    if (!probe.isReady) return probe;
    final scope = target.scope;
    final server = _serverOf(target);
    final carried = probe.bundledVersion;
    final now = ref.read(pushClockProvider)();
    // Not older any more (updated here, by the Update button, or by the
    // server's admin), or another server now: nothing is left unfinished.
    final stored = state.failures[scope];
    if (stored != null &&
        (stored.server != server ||
            (pushPluginVersionParts(probe.pluginVersion) != null &&
                !pushPluginOlder(probe.pluginVersion, stored.version)))) {
      await _forget(scope);
      checkpoint();
    }
    await _restartIfOwed(target, backend);
    final skip = pushPluginUpdateSkip(
      automatic: state.automatic,
      updatable: probe.pluginUpdatable && backend is PushPluginUpdatable,
      installed: probe.pluginVersion,
      carried: carried,
      busy: _busy(target),
      now: now,
      failure: state.failures[scope],
      lastAttempt: _attempts['$scope|$server|$carried'],
    );
    if (skip != null || carried == null || backend is! PushPluginUpdatable) {
      return probe;
    }
    final updater = backend as PushPluginUpdatable;
    _attempts['$scope|$server|$carried'] = now;
    final String? installed;
    try {
      installed = await updater.updatePlugin(carried);
    } on PushBackendException catch (error) {
      await _failed(
        scope,
        PushPluginUpdateFailure(
          version: carried,
          installed: probe.pluginVersion,
          refused: error.failure.detail == 'update_refused',
          server: server,
        ),
      );
      checkpoint();
      return await _probeAgain(backend, checkpoint) ?? probe;
    }
    checkpoint();
    if (installed == null) return probe;
    await _finished(scope, installed);
    checkpoint();
    if (backend is HermesDashboardPushBackend) {
      if (_busy(target) || !await backend.restartGateway()) {
        _restartOwed.add(scope);
      }
      checkpoint();
    }
    return await _probeAgain(backend, checkpoint) ??
        PushProbe.ready(
          serverVersion: probe.serverVersion,
          pluginVersion: installed,
          bundledVersion: carried,
        );
  }

  /// Scopes whose Hermes gateway still runs the plugin it had before an
  /// update: a turn or watch held its restart back, or it was not back in
  /// time. Tried again at the next check of this app run.
  final Set<String> _restartOwed = {};

  Future<void> _restartIfOwed(PushTarget target, PushBackend backend) async {
    if (!_restartOwed.contains(target.scope) ||
        backend is! HermesDashboardPushBackend ||
        _busy(target)) {
      return;
    }
    if (await backend.restartGateway()) _restartOwed.remove(target.scope);
  }

  /// The probe again, or null when it isn't ready or fails.
  Future<PushProbe?> _probeAgain(
    PushBackend backend,
    void Function() checkpoint,
  ) async {
    try {
      final again = await backend.probe();
      checkpoint();
      return again.isReady ? again : null;
    } on PushBackendException {
      return null;
    }
  }

  /// Whether a Hermes reply of this app may be on its way through
  /// [target]'s gateway: a turn it runs (on any connection; the registry
  /// does not say which), or a watch it sent there that still lasts. A turn
  /// another device started is not seen.
  bool _busy(PushTarget target) {
    if (target is! HermesPushTarget) return false;
    return ref.read(hermesRunRegistryProvider).hasActiveRuns ||
        ref.read(hermesPushWatchesProvider).anyWatched(target.connectionId);
  }

  static String? _serverOf(PushTarget target) =>
      switch (target.serverIdentity) {
        final identity? => sha256.convert(utf8.encode(identity)).toString(),
        null => null,
      };

  Future<void> _finished(String scope, String version) async {
    final failures = {...state.failures}..remove(scope);
    state = state.copyWith(
      updatedTo: {...state.updatedTo, scope: version},
      failures: failures,
    );
    await _saveFailures(failures);
  }

  Future<void> _failed(String scope, PushPluginUpdateFailure failure) async {
    final failures = {...state.failures, scope: failure};
    state = state.copyWith(
      updatedTo: {...state.updatedTo}..remove(scope),
      failures: failures,
    );
    await _saveFailures(failures);
  }

  Future<void> _forget(String scope) async {
    final failures = {...state.failures}..remove(scope);
    state = state.copyWith(failures: failures);
    await _saveFailures(failures);
  }

  Future<void> _saveFailures(Map<String, PushPluginUpdateFailure> failures) =>
      _settings.savePluginUpdateFailures({
        for (final MapEntry(:key, :value) in failures.entries)
          key: value.toJson(),
      });
}

/// [PushPluginUpdates.probe], for the push coordinator's setup.
Future<PushProbe> probePushPlugin(
  Ref ref,
  PushTarget target,
  PushBackend backend,
  void Function() checkpoint,
) => ref
    .read(pushPluginUpdatesProvider.notifier)
    .probe(target, backend, checkpoint);

/// Conduit's push plugin updates ([PushPluginUpdates]).
final pushPluginUpdatesProvider =
    NotifierProvider<PushPluginUpdates, PushPluginUpdateState>(
      PushPluginUpdates.new,
    );
