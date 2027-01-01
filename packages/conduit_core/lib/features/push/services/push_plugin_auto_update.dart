import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesRunRegistryProvider;
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushClockProvider;
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:conduit_core/features/push/services/push_settings_store.dart';

/// An update of a server's push plugin that did not finish: Conduit tried
/// [version] while [installed] kept running. A [refused] one (Hermes
/// blocked it or asked for consent) is not tried again by itself.
final class PushPluginUpdateFailure {
  const PushPluginUpdateFailure({
    required this.version,
    required this.installed,
    this.refused = false,
  });

  final String version;
  final String? installed;
  final bool refused;

  Map<String, Object?> toJson() => {
    'version': version,
    'installed': ?installed,
    if (refused) 'refused': true,
  };

  static PushPluginUpdateFailure? fromJson(Object? json) {
    if (json is! Map || json['version'] is! String) return null;
    final installed = json['installed'];
    return PushPluginUpdateFailure(
      version: json['version'] as String,
      installed: installed is String ? installed : null,
      refused: json['refused'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PushPluginUpdateFailure &&
      other.version == version &&
      other.installed == installed &&
      other.refused == refused;

  @override
  int get hashCode => Object.hash(version, installed, refused);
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

  /// A Hermes turn of this app is running. Hermes swaps the plugin's modules
  /// in its running gateway as it installs, and the plugin keeps a turn's
  /// reply in them until the turn ends: a swap in between loses its push.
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

  int _asked = 0;

  /// Turns automatic updates on or off for every account. Off counts at once, on
  /// only once it is stored: nothing is updated on a yes that the device refused.
  Future<void> setAutomatic(bool value) async {
    final asked = ++_asked;
    if (!value) state = state.copyWith(automatic: false);
    try {
      await _settings.setAutoUpdatePlugins(value);
    } finally {
      if (ref.mounted && asked == _asked) {
        state = state.copyWith(automatic: _settings.autoUpdatePlugins);
      }
    }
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

  /// [scope]'s connection was moved to another server, profile or key, or
  /// removed: nothing about its old server holds for it.
  void moved(String scope) {
    _attempts.removeWhere((key, _) => key.startsWith('$scope|'));
    final failed = state.failures.containsKey(scope);
    if (!failed && !state.updatedTo.containsKey(scope)) return;
    state = state.copyWith(
      updatedTo: {...state.updatedTo}..remove(scope),
      failures: {...state.failures}..remove(scope),
    );
    if (failed) unawaited(_saveFailures(state.failures));
  }

  /// [target]'s probe through [backend], after updating its plugin first
  /// when [pushPluginUpdateSkip] allows: the probe then says what runs
  /// after. Runs inside the target's setup, under its scope lock;
  /// [checkpoint] throws once a removal or sign-out overtook the setup.
  ///
  /// An update counts only once the server confirms the new version. After
  /// a try, whatever came of it, the server is asked again and its answer
  /// stands; only when it gives none does the setup go on with what is
  /// known. A Hermes dashboard runs its old copy until Hermes restarts, which
  /// is never done from here.
  Future<PushProbe> probe(
    PushTarget target,
    PushBackend backend,
    void Function() checkpoint,
  ) async {
    final probe = await backend.probe();
    checkpoint();
    if (!probe.isReady) return probe;
    final scope = target.scope;
    final carried = probe.bundledVersion;
    final now = ref.read(pushClockProvider)();
    final onServer = probe.installedPluginVersion ?? probe.pluginVersion;
    // Not older any more (updated here, by the Update button, or by the
    // server's admin): nothing is left unfinished.
    final stored = state.failures[scope];
    if (stored != null &&
        pushPluginVersionParts(onServer) != null &&
        !pushPluginOlder(onServer, stored.version)) {
      await _forget(scope);
      checkpoint();
    }
    final skip = pushPluginUpdateSkip(
      automatic: state.automatic,
      updatable: probe.pluginUpdatable && backend is PushPluginUpdatable,
      installed: onServer,
      carried: carried,
      busy: _busy(target),
      now: now,
      failure: state.failures[scope],
      lastAttempt: _attempts['$scope|$carried'],
    );
    if (skip != null || carried == null || backend is! PushPluginUpdatable) {
      return probe;
    }
    final updater = backend as PushPluginUpdatable;
    _attempts['$scope|$carried'] = now;
    // Asked as the write is about to go, each time it is sent: a sign-out,
    // a removal, the switch or a turn started since holds it back, which is
    // no try. It never throws, into a transport about to send.
    bool mayWrite() {
      _attempts.remove('$scope|$carried');
      try {
        checkpoint();
      } on Exception {
        return false;
      }
      if (!state.automatic || _busy(target)) return false;
      _attempts['$scope|$carried'] = now;
      return true;
    }

    String? installed;
    try {
      installed = await updater.updatePlugin(carried, mayWrite);
    } on PushBackendException catch (error) {
      checkpoint();
      await _failed(
        scope,
        PushPluginUpdateFailure(
          version: carried,
          installed: onServer,
          refused: error.failure.detail == 'update_refused',
        ),
      );
    }
    checkpoint();
    if (installed != null) {
      await _finished(scope, installed);
      checkpoint();
    }
    final again = await _askAgain(backend, checkpoint);
    if (installed == null) return again ?? probe;
    final hermes = backend is HermesDashboardPushBackend;
    if (again != null &&
        (!again.isReady || !hermes || again.installedPluginVersion != null)) {
      return again;
    }
    // What the update confirmed, where the server didn't say it again. An
    // answer's own versions stand, one it couldn't read included.
    final known = again ?? probe;
    return PushProbe.ready(
      serverVersion: known.serverVersion,
      pluginVersion: hermes ? known.pluginVersion : installed,
      installedPluginVersion: hermes ? installed : null,
      bundledVersion: carried,
    );
  }

  /// What the server says now, or null when it didn't say (no answer, or an
  /// error of its own): being switched off or signed out of is an answer.
  Future<PushProbe?> _askAgain(
    PushBackend backend,
    void Function() checkpoint,
  ) async {
    try {
      final again = await backend.probe();
      checkpoint();
      return again.outcome == PushProbeOutcome.failed ? null : again;
    } on PushBackendException {
      return null;
    }
  }

  /// Whether a Hermes turn of this app runs, on any connection (the registry
  /// does not say which). A turn another device started is not seen. A watch
  /// alone is no reason to wait: watches are on Hermes's disk, outside the
  /// plugin.
  bool _busy(PushTarget target) =>
      target is HermesPushTarget &&
      ref.read(hermesRunRegistryProvider).hasActiveRuns;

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
