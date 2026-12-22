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
    refused = false;
    cancelled = [];
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    other = await FakeHermesGateway.start();
    addTearDown(other.close);
    other.rest['GET /api/cron/jobs'] = (_, _) => (200, <Object?>[]);
    gateway.rest['GET /api/cron/jobs'] = (_, _) => listFails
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

  Future<HermesJobs> stop() =>
      admin.stopJob(_job, connection: hermes.connection.current);

  List<String> kinds(HermesJobs jobs) => [for (final n in jobs.notices) n.kind];

  /// Run Now, whose trigger Hermes answers only once the run ends: never,
  /// here.
  Future<HermesJobs> runNow() {
    final ends = Completer<void>();
    addTearDown(ends.complete);
    gateway.holds['POST /api/cron/jobs/$_job/trigger'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: ends,
    );
    return admin.runJob(_job, connection: hermes.connection.current);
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

  test('a Stop offered for a run that has ended leaves a later run '
      'alone', () async {
    execution = run('run-1', 'running');
    expect((await admin.jobs()).jobs.single.running, isTrue);
    execution = run('run-2', 'running');

    final stopped = await stop();

    expect(cancelled, isEmpty);
    expect(kinds(stopped), ['finishedBeforeStop']);
    expect(stopped.jobs.single.running, isTrue);
    expect(stopped.jobs.single.stopping, isFalse);

    // The list that came with it shows run-2: a Stop now is for that one.
    expect((await stop()).jobs.single.stopping, isTrue);
    expect(cancelled, ['run-2']);
  });

  test('a Stop is sent when the list cannot say which run is live', () async {
    execution = run('run-1', 'running');
    await admin.jobs();
    listFails = true;

    final stopping = await stop();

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

  test('a Stop still waiting when another connection comes into use is '
      'settled once its own is back', () async {
    execution = run('run-1', 'running');
    await admin.jobs();
    expect((await stop()).jobs.single.stopping, isTrue);

    use(other);
    final others = await admin.jobs();
    expect(others.jobs, isEmpty);
    expect(others.notices, isEmpty);

    execution = run('run-1', 'cancelled');
    use(gateway);
    expect(kinds(await admin.jobs()), ['stopped']);
  });
}
