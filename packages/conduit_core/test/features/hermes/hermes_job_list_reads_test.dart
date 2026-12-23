import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_job_stop.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _cancel = 'POST /api/cron/jobs/job-1/cancel';

/// Answers each route with what it holds when asked.
final class _RoutesAdapter implements HttpClientAdapter {
  _RoutesAdapter([Map<String, (int, Object?)>? routes]) : routes = routes ?? {};

  final Map<String, (int, Object?)> routes;
  final requests = <({String path})>[];

  /// When set, the next request waits for it before it is answered, with
  /// what its route held when it was asked.
  Completer<void>? hold;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    if (options.uri.path != '/api/status') {
      requests.add((path: options.uri.path));
    }
    final asked = routes[key];
    final held = hold;
    hold = null;
    await held?.future;
    final (status, body) =
        asked ??
        switch (options.uri.path) {
          '/api/status' => (
            200,
            {'auth_required': false, 'gateway_running': true},
          ),
          '/api/cron/jobs' when options.method == 'GET' => (200, <Object>[]),
          _ => (200, {'ok': true}),
        };
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

/// The app's place, moved by a test.
final class _Lifecycle implements AppLifecyclePort {
  @override
  AppLifecyclePhase? current = AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => const Stream.empty();
}

HermesDesktopApiService _service(_RoutesAdapter adapter) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopProfile: 'ops',
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = adapter,
  );
  addTearDown(service.close);
  return service;}

ProviderContainer containerFor(HermesDesktopApiService service) {
  final container = ProviderContainer(
    overrides: [hermesApiServiceProvider.overrideWithValue(service)],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  group('a list that could not be read', () {
    const listed = 'GET /api/cron/jobs';
    const failure = (503, <String, Object?>{});
    const read = (
      200,
      [
        {'id': 'job-1', 'prompt': 'Water', 'schedule': '0 7 * * *'},
      ],
    );
    int asked(_RoutesAdapter adapter) =>
        adapter.requests.where((r) => r.path == '/api/cron/jobs').length;

    void looked(
      String name,
      void Function(
        FakeAsync async,
        _RoutesAdapter adapter,
        ProviderContainer container,
        _Lifecycle lifecycle,
      )
      body,
    ) => test(name, () {
      fakeAsync((async) {
        final adapter = _RoutesAdapter({listed: failure});
        final lifecycle = _Lifecycle();
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(_service(adapter)),
            appLifecycleProvider.overrideWithValue(lifecycle),
          ],
        );
        body(async, adapter, container, lifecycle);
        container.dispose();
        async.flushMicrotasks();
        check(async.pendingTimers).isEmpty();
      });
    });

    looked('is asked for again while somebody looks at it', (
      async,
      adapter,
      container,
      lifecycle,
    ) {
      container.listen(hermesJobsProvider, (_, _) {});
      async.elapse(const Duration(seconds: 1));
      final first = asked(adapter);
      async.elapse(const Duration(seconds: 15));
      check(asked(adapter)).equals(first * 2);
      check(container.read(hermesJobsProvider).hasError).isTrue();

      lifecycle.current = AppLifecyclePhase.paused;
      async.elapse(const Duration(minutes: 2));
      check(asked(adapter)).equals(first * 2);

      lifecycle.current = AppLifecyclePhase.resumed;
      adapter.routes[listed] = read;
      async.elapse(const Duration(seconds: 15));
      check(container.read(hermesJobsProvider).value).isNotNull().length
          .equals(1);
      final done = asked(adapter);
      async.elapse(const Duration(minutes: 2));
      check(asked(adapter)).equals(done);
    });

    looked('is left alone when nobody looks, and read anew when somebody '
        'does', (async, adapter, container, _) {
      final looking = container.listen(hermesJobsProvider, (_, _) {});
      async.elapse(const Duration(seconds: 1));
      looking.close();
      final before = asked(adapter);
      async.elapse(const Duration(minutes: 2));
      // Nor by a glance that does not follow it, as the Mac's service reads.
      check(container.read(hermesJobsProvider).isLoading).isFalse();
      async.elapse(const Duration(seconds: 1));
      check(asked(adapter)).equals(before);

      adapter.routes[listed] = read;
      container.listen(hermesJobsProvider, (_, _) {});
      async.elapse(const Duration(milliseconds: 100));
      check(container.read(hermesJobsProvider).value).isNotNull();
    });

    looked('beside rows from before is asked for again too', (
      async,
      adapter,
      container,
      _,
    ) {
      adapter.routes[listed] = read;
      container.listen(hermesJobsProvider, (_, _) {});
      async.elapse(const Duration(seconds: 1));
      adapter.routes[listed] = failure;
      container.invalidate(hermesJobsProvider);
      async.elapse(const Duration(seconds: 1));
      check(container.read(hermesJobsProvider))
        ..has((s) => s.hasError, 'hasError').isTrue()
        ..has((s) => s.value, 'value').isNotNull();

      adapter.routes[listed] = (200, <Object>[]);
      async.elapse(const Duration(seconds: 15));
      check(container.read(hermesJobsProvider))
        ..has((s) => s.hasError, 'hasError').isFalse()
        ..has((s) => s.value, 'value').isNotNull().isEmpty();
    });
  });

  test('a read from before a Stop that fails after it says nothing of '
      'it', () async {
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (200, <Object>[]),
      _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
    });
    final container = containerFor(_service(adapter));
    final jobs = container.read(hermesJobsProvider.notifier);
    await container.read(hermesJobsProvider.future);
    adapter.routes['GET /api/cron/jobs'] = (503, <String, Object?>{});
    final held = adapter.hold = Completer<void>();
    final older = jobs.refreshQuietly();
    await pumpEventQueue();
    adapter.routes['GET /api/cron/jobs'] = (200, <Object>[]);
    await jobs.stopRun('job-1');
    held.complete();

    // Null is a list that cannot be read now, which this one is not.
    check(await older).isNotNull();
  });

  // Hermes took a Stop for exec-1; pressed again, only a list just read
  // can say that exec-1, and not the run after it, is what it would stop.
  for (final (:name, :list, :sent, :outcome) in [
    (name: 'the same run', list: 'exec-1', sent: true, outcome: 'cancelled'),
    (name: 'the next run', list: 'exec-2', sent: false, outcome: 'cancelled'),
    (name: 'no list', list: null, sent: false, outcome: 'unchecked'),
    (name: 'a lost ledger', list: '', sent: false, outcome: 'unchecked'),
  ]) {
    for (final run in ['exec-1', null]) {
      test('a second Stop with $name to go by is ${sent ? '' : 'not '}sent, '
          'pressed on ${run ?? 'a run never named'}', () async {
        final adapter = _RoutesAdapter({
          'GET /api/cron/jobs': (503, <String, Object?>{}),
          _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
        });
        final container = containerFor(_service(adapter));
        final jobs = container.read(hermesJobsProvider.notifier);
        int cancels() => adapter.requests
            .where((r) => r.path.endsWith('/cancel'))
            .length;
        await jobs.stopRun('job-1', run: run);
        check(cancels()).equals(1);

        if (list != null) {
          adapter.routes['GET /api/cron/jobs'] = (
            200,
            [
              {
                'id': 'job-1',
                'prompt': 'Water',
                'schedule': '0 7 * * *',
                'latest_execution': list.isEmpty
                    ? null
                    : {'id': list, 'status': 'running'},
              },
            ],
          );
        }
        final second = jobs.stopRun('job-1', run: run);
        if (outcome == 'unchecked') {
          await check(second).throws<HermesJobStopUncheckedException>();
        } else {
          check((await second).cancelled).isTrue();
        }
        check(cancels()).equals(sent ? 2 : 1);

        // One run anew since is another run: its first Stop is sent.
        await jobs.runNow('job-1');
        adapter.routes['GET /api/cron/jobs'] = (503, <String, Object?>{});
        final before = cancels();
        await jobs.stopRun('job-1');
        check(cancels()).equals(before + 1);
      });
    }
  }
}
