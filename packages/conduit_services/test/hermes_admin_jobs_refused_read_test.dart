@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

const _job = 'j-kiln';

final class _Config extends HermesConfigController {
  _Config(this._first);

  final HermesConfig _first;

  @override
  HermesConfig build() => _first;

  void use(HermesConfig config) => state = config;
}

/// The scheduled agents of a Desktop Gateway when the list cannot be read
/// again after a change (#1864).
void main() {
  late FakeHermesGateway gateway;
  late FakeHermesGateway other;
  late ProviderContainer container;
  late HermesService hermes;
  late HermesAdminService admin;

  // The job's newest attempt, and why its list cannot be read now: the
  // gateway fails it, or Tailscale refuses it.
  Map<String, Object?>? execution;
  late bool listFails;
  // The lists answered before they fail; null: as [listFails] says.
  int? listsLeft;
  // Whether Tailscale refuses the ones after them, rather than the gateway.
  late bool refusedAfter;
  late bool refused;
  late List<String> cancelled;

  HermesConfig configOf(FakeHermesGateway gateway) => HermesConfig(
    enabled: true,
    baseUrl: gateway.baseUrl,
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  );

  Map<String, Object?> run(String id, String status) => {
    'id': id,
    'status': status,
  };

  bool live(Map<String, Object?>? run) => run?['status'] == 'running';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    execution = null;
    listFails = false;
    listsLeft = null;
    refusedAfter = false;
    refused = false;
    cancelled = [];
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    other = await FakeHermesGateway.start();
    addTearDown(other.close);
    other.rest['GET /api/cron/jobs'] = (_, _) => (200, <Object?>[]);
    bool failing() {
      final left = listsLeft;
      if (left == null) return listFails;
      if (left == 0) return true;
      listsLeft = left - 1;
      if (left == 1) refused = refusedAfter;
      return false;
    }

    gateway.rest['GET /api/cron/jobs'] = (_, _) => failing()
        ? (503, <String, Object?>{})
        : (
            200,
            [
              {
                'id': _job,
                'name': 'Kiln check',
                'prompt': 'Check the kiln',
                'schedule': '0 9 * * *',
                'latest_execution': execution,
                'live_execution': live(execution) ? execution : null,
              },
            ],
          );
    // Stops whichever run is live, as Hermes does: the route takes no run.
    gateway.rest['POST /api/cron/jobs/$_job/cancel'] = (_, _) {
      if (!live(execution)) return (200, {'cancelled': false});
      final id = execution!['id']! as String;
      cancelled.add(id);
      return (200, {'cancelled': true, 'execution_id': id});
    };
    container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(() => _Config(configOf(gateway))),
        hermesApiServiceProvider.overrideWith((ref) {
          final config = ref.watch(hermesConfigProvider);
          final service = HermesDesktopApiService(
            config: config,
            dio: Dio(BaseOptions(baseUrl: config.baseUrl))
              ..interceptors.add(
                InterceptorsWrapper(
                  onRequest: (options, handler) =>
                      refused && options.uri.path == '/api/cron/jobs'
                      ? handler.reject(
                          DioException(
                            requestOptions: options,
                            error: witnessed(
                              const TailscaleRouteRefused(
                                TailscaleRefusalReason.off,
                                always: true,
                              ),
                            ),
                          ),
                        )
                      : handler.next(options),
                ),
              ),
          );
          ref.onDispose(service.close);
          return service;
        }),
      ],
    );
    addTearDown(container.dispose);
    hermes = HermesService(container, events: EventBus());
    addTearDown(hermes.dispose);
    admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
  });

  void use(FakeHermesGateway gateway) =>
      (container.read(hermesConfigProvider.notifier) as _Config).use(
        configOf(gateway),
      );

  /// Stop, pressed on a row that showed [run].
  Future<HermesJobs> stop({String? run}) =>
      admin.stopJob(_job, run: run, connection: hermes.connection.current);

  /// Holds the next [request] back: when it arrived, and what lets it go.
  ({Completer<void> arrived, Completer<void> release}) hold(String request) {
    final held = (arrived: Completer<void>(), release: Completer<void>());
    addTearDown(() {
      if (!held.release.isCompleted) held.release.complete();
    });
    gateway.holds[request] = (
      matches: (_) => true,
      arrived: held.arrived,
      release: held.release,
    );
    return held;
  }

  List<String> kinds(HermesJobs jobs) => [for (final n in jobs.notices) n.kind];

  /// Run Now, whose trigger Hermes answers only once the run ends: never,
  /// here. The time it has to refuse the run passes at once.
  Future<HermesJobs> runNow() {
    hold('POST /api/cron/jobs/$_job/trigger');
    return runZoned(
      () => admin.runJob(_job, connection: hermes.connection.current),
      zoneSpecification: ZoneSpecification(
        createTimer: (_, parent, zone, duration, fire) => parent.createTimer(
          zone,
          duration == kHermesRunRefusalWindow ? Duration.zero : duration,
          fire,
        ),
      ),
    );
  }

  test('a Run Now whose list is refused after still shows the job '
      'running', () async {
    expect((await admin.jobs()).jobs.single.running, isFalse);
    refused = true;

    final ran = await runNow();

    expect(ran.listFailed, isTrue);
    expect(ran.scheduling, isTrue);
    expect(ran.jobs.map((j) => (j.id, j.running)), [(_job, true)]);
  });

  for (final (:then, :refuses) in [
    (then: 'fails', refuses: false),
    (then: 'is refused', refuses: true),
  ]) {
    test('a Stop offered for a run that has ended leaves a later run alone and '
        'shows it, though the list $then after', () async {
      execution = run('run-1', 'running');
      final shown = (await admin.jobs()).jobs.single.runId;
      expect(shown, 'run-1');
      execution = run('run-2', 'running');
      // The list read before the Stop is the last that can be.
      listsLeft = 1;
      refusedAfter = refuses;

      final stopped = await stop(run: shown);

      expect(cancelled, isEmpty);
      expect(kinds(stopped), ['finishedBeforeStop']);
      expect(stopped.listFailed, isTrue);
      final row = stopped.jobs.single;
      expect((row.runId, row.running, row.stopping), ('run-2', true, false));

      // A Stop now is for that one.
      expect((await stop(run: row.runId)).jobs.single.stopping, isTrue);
      expect(cancelled, ['run-2']);
    });
  }

  test('a Stop is for the run its row showed, though a later list and a Run '
      'Now still out know another', () async {
    await admin.jobs();
    await runNow();
    execution = run('run-1', 'running');
    final shown = (await admin.jobs()).jobs.single.runId;
    execution = run('run-2', 'running');
    // Answered, and not drawn yet when Stop is pressed.
    await admin.jobs();

    expect(kinds(await stop(run: shown)), ['finishedBeforeStop']);
    expect(cancelled, isEmpty);
  });

  test(
    'a change whose list fails after says so, and a poll does not',
    () async {
      await admin.jobs();
      listFails = true;

      expect((await runNow()).listFailed, isTrue);
      expect((await admin.jobs()).listFailed, isFalse);
    },
  );

  for (final (:how, :after, :said) in [
    (how: 'cancelled', after: ('run-1', 'cancelled'), said: ['stopped']),
    (how: 'finished', after: ('run-1', 'completed'), said: <String>[]),
    (how: 'gone from the list', after: ('run-2', 'running'), said: <String>[]),
    (how: 'without any run listed', after: null, said: <String>[]),
  ]) {
    test('a Stop whose answer a switch of connection lost waits for its run, '
        'and says $said once that is $how', () async {
      execution = run('run-1', 'running');
      await admin.jobs();
      final cancel = hold('POST /api/cron/jobs/$_job/cancel');
      final stopping = expectLater(stop(run: 'run-1'), throwsA(anything));
      await cancel.arrived.future;
      use(other);
      await admin.jobs();
      await stopping;

      // Hermes may have the Stop, or not: a run still going tells neither.
      use(gateway);
      final back = await admin.jobs();
      expect(back.notices, isEmpty);
      final row = back.jobs.single;
      expect((row.running, row.stopping), (true, false));

      execution = after == null ? null : run(after.$1, after.$2);
      expect(kinds(await admin.jobs()), said);
      // Settled: a list that shows it later says nothing more.
      execution = run('run-1', 'cancelled');
      expect((await admin.jobs()).notices, isEmpty);
    });
  }

  test('a client built again for the same connection keeps the rows', () async {
    execution = run('run-1', 'running');
    await admin.jobs();
    refused = true;
    container.invalidate(hermesApiServiceProvider);
    container.read(hermesApiServiceProvider);

    final stopping = await stop(run: 'run-1');

    expect(cancelled, ['run-1']);
    expect(stopping.jobs.map((j) => (j.id, j.stopping)), [(_job, true)]);
  });

  test('a Stop is sent when the list cannot say which run is live', () async {
    execution = run('run-1', 'running');
    await admin.jobs();
    listFails = true;

    final stopping = await stop(run: 'run-1');

    expect(cancelled, ['run-1']);
    expect(stopping.jobs.single.stopping, isTrue);
  });

  test('a Stop of a run just started is sent though the list cannot be '
      'read, and says how it ended only once one is', () async {
    await admin.jobs();
    // The rows known are from before the run.
    listFails = true;
    await runNow();
    execution = run('run-1', 'running');

    final stopping = await stop();

    expect(cancelled, ['run-1']);
    expect(stopping.notices, isEmpty);
    expect(stopping.jobs.single.stopping, isTrue);

    execution = run('run-1', 'cancelled');
    listFails = false;
    final read = await admin.jobs();
    expect(kinds(read), ['stopped']);
    expect(read.jobs.single.stopping, isFalse);
  });

  for (final (:first, :refuses) in [
    (first: 'fails', refuses: false),
    (first: 'is refused', refuses: true),
  ]) {
    test('a Stop still waiting when another connection comes into use is shown '
        'once its own is back, though the first read there $first, and settled '
        'by the next', () async {
      execution = run('run-1', 'running');
      await admin.jobs();
      expect((await stop(run: 'run-1')).jobs.single.stopping, isTrue);

      use(other);
      final others = await admin.jobs();
      expect(others.jobs, isEmpty);
      expect(others.notices, isEmpty);

      execution = run('run-1', 'cancelled');
      listFails = !refuses;
      refused = refuses;
      use(gateway);
      final back = await admin.jobs();
      expect(back.jobs.map((j) => (j.id, j.stopping)), [(_job, true)]);
      expect(back.notices, isEmpty);

      listFails = refused = false;
      expect(kinds(await admin.jobs()), ['stopped']);
    });
  }
}
