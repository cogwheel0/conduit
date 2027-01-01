import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_job_stop.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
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

  final _changes = StreamController<AppLifecyclePhase>.broadcast(sync: true);

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  void move(List<AppLifecyclePhase> phases) {
    for (final phase in phases) {
      _changes.add(current = phase);
    }
  }
}

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool online) => state = online;
}

HermesDesktopApiService _service(
  _RoutesAdapter adapter, {
  String baseUrl = 'https://hermes.example',
}) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: baseUrl,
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

/// The connection in use, switched by a test.
final class _InUse extends Notifier<HermesDesktopApiService> {
  _InUse(this.first);

  final HermesDesktopApiService first;

  @override
  HermesDesktopApiService build() => first;

  void use(HermesDesktopApiService service) => state = service;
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
    void look(ProviderContainer container, [bool looks = true]) =>
        container.read(hermesJobsProvider.notifier).looking('page', looks);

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
      look(container);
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
      // Followed all along, as a page that was left and a closed drawer do.
      container.listen(hermesJobsProvider, (_, _) {});
      look(container);
      async.elapse(const Duration(seconds: 1));
      look(container, false);
      final before = asked(adapter);
      async.elapse(const Duration(minutes: 2));
      check(asked(adapter)).equals(before);
      check(async.periodicTimerCount).equals(0);

      adapter.routes[listed] = read;
      look(container);
      async.elapse(const Duration(milliseconds: 100));
      check(container.read(hermesJobsProvider).value).isNotNull();
      check(async.periodicTimerCount).equals(0);
    });

    looked('beside rows from before is asked for again too', (
      async,
      adapter,
      container,
      _,
    ) {
      adapter.routes[listed] = read;
      container.listen(hermesJobsProvider, (_, _) {});
      look(container);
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

  group('conversations that could not be read', () {
    const chats = 'GET /api/sessions';
    const jobs = 'GET /api/cron/jobs';
    const failure = (503, <String, Object?>{});
    const listed = (
      200,
      {
        'sessions': [
          {'id': 'chat-1', 'title': 'Tide tables'},
        ],
        'total': 1,
      },
    );
    final online = NotifierProvider<_Online, bool>(_Online.new);

    late ProviderSubscription<void> onScreen;
    void look(ProviderContainer container) => onScreen = container.listen(
      hermesFailedListReadsProvider,
      (_, _) {},
    );

    /// [event] makes the lists be read again while they are on screen, and
    /// only once it happens.
    void readOn(
      String name,
      void Function(
        FakeAsync async,
        ProviderContainer container,
        _Lifecycle lifecycle,
        _RoutesAdapter adapter,
      )
      event, {
      bool reads = true,
    }) => test('$name ${reads ? 'reads them again' : 'does not'}', () {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      fakeAsync((async) {
        final adapter = _RoutesAdapter({chats: failure, jobs: failure});
        final lifecycle = _Lifecycle();
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(_service(adapter)),
            appLifecycleProvider.overrideWithValue(lifecycle),
            isOnlineProvider.overrideWith((ref) => ref.watch(online)),
          ],
        );
        addTearDown(container.dispose);
        int asked() =>
            adapter.requests.where((r) => r.path == '/api/sessions').length;
        container
          ..listen(hermesSessionsProvider, (_, _) {})
          ..listen(hermesArchivedSessionsProvider, (_, _) {})
          ..listen(hermesJobsProvider, (_, _) {})
          ..listen(isOnlineProvider, (_, _) {});
        async.elapse(const Duration(seconds: 1));
        look(container);
        async.elapse(const Duration(seconds: 1));
        check(container.read(hermesSessionsProvider).hasError).isTrue();
        final before = asked();

        // Nothing happens, so nothing is asked.
        async.elapse(const Duration(minutes: 5));
        check(asked()).equals(before);

        adapter.routes[chats] = listed;
        event(async, container, lifecycle, adapter);
        async.elapse(const Duration(seconds: 1));
        check(container.read(hermesSessionsProvider).hasError).equals(!reads);
        check(container.read(hermesArchivedSessionsProvider).hasError)
            .equals(!reads);
        if (!reads) return check(asked()).equals(before);

        // Read, they are left alone; and so is a list nobody sees.
        final read = asked();
        lifecycle.move([.paused, .resumed]);
        async.elapse(const Duration(seconds: 1));
        check(asked()).equals(read);
        adapter.routes[chats] = failure;
        onScreen.close();
        container.invalidate(hermesSessionsProvider);
        async.elapse(const Duration(seconds: 1));
        final hidden = asked();
        lifecycle.move([.paused, .resumed]);
        async.elapse(const Duration(seconds: 1));
        check(asked()).equals(hidden);
      });
    });

    readOn('the app coming to the front', (async, _, lifecycle, _) {
      lifecycle.move([.inactive, .hidden, .paused, .hidden, .inactive]);
      lifecycle.move([.resumed]);
    });
    readOn(
      'a pulled notification shade',
      (async, _, lifecycle, _) => lifecycle.move([.inactive, .resumed]),
      reads: false,
    );
    readOn('the network coming back', (async, container, _, _) {
      container.read(online.notifier).set(false);
      async.elapse(const Duration(seconds: 1));
      container.read(online.notifier).set(true);
    });
    readOn('a schedules list that can be read again', (
      async,
      container,
      _,
      adapter,
    ) {
      adapter.routes[jobs] = (200, <Object>[]);
      container.read(hermesJobsProvider.notifier).looking('page', true);
    });
    readOn('coming on screen', (async, container, _, _) {
      onScreen.close();
      async.elapse(const Duration(seconds: 1));
      look(container);
    });
  });

  for (final lateFails in [true, false]) {
    test('a reload that ${lateFails ? 'fails' : 'answers'} after a quiet read '
        'asked later leaves that one shown', () {
      fakeAsync((async) {
        (int, Object?) list(String status) => (
          200,
          [
            {
              'id': 'job-1',
              'prompt': 'Water',
              'schedule': '0 7 * * *',
              'latest_execution': {'id': 'exec-1', 'status': status},
            },
          ],
        );
        const jobs = 'GET /api/cron/jobs';
        final adapter = _RoutesAdapter({jobs: list('running')});
        final container = containerFor(_service(adapter));
        container.listen(hermesJobsProvider, (_, _) {});
        async.elapse(const Duration(seconds: 1));

        if (lateFails) adapter.routes[jobs] = (503, <String, Object?>{});
        final held = adapter.hold = Completer<void>();
        container
          ..invalidate(hermesJobsProvider)
          ..read(hermesJobsProvider);
        async.elapse(const Duration(milliseconds: 100));
        // The reload is the one that is held.
        check(adapter.hold).isNull();
        adapter.routes[jobs] = list('completed');
        List<HermesJob>? quiet;
        unawaited(
          container
              .read(hermesJobsProvider.notifier)
              .refreshQuietly()
              .then((jobs) => quiet = jobs),
        );
        async.elapse(const Duration(seconds: 1));
        check(quiet).isNotNull().single.has((j) => j.runInFlight, 'running')
            .isFalse();
        held.complete();
        async.elapse(const Duration(seconds: 1));

        check(container.read(hermesJobsProvider))
          ..has((s) => s.hasError, 'hasError').isFalse()
          ..has((s) => s.value!.single.runInFlight, 'running').isFalse();
      });
    });
  }

  test('a quiet read that succeeds ends the asking', () {
    fakeAsync((async) {
      final adapter = _RoutesAdapter({
        'GET /api/cron/jobs': (503, <String, Object?>{}),
      });
      final container = containerFor(_service(adapter));
      container.listen(hermesJobsProvider, (_, _) {});
      final jobs = container.read(hermesJobsProvider.notifier)
        ..looking('page', true);
      async.elapse(const Duration(seconds: 1));
      check(async.periodicTimerCount).equals(1);
      adapter.routes['GET /api/cron/jobs'] = (200, <Object>[]);
      unawaited(jobs.refreshQuietly());
      async.elapse(const Duration(seconds: 1));
      check(async.periodicTimerCount).equals(0);
    });
  });

  test('a job turned off shows so at once, also over a read from before it, '
      'and as it was where that is refused', () async {
    const listed = 'GET /api/cron/jobs';
    const pause = 'POST /api/cron/jobs/job-1/pause';
    (int, Object?) list({required bool on}) => (
      200,
      [
        {
          'id': 'job-1',
          'prompt': 'Water',
          'schedule': '0 7 * * *',
          'enabled': on,
          'state': on ? 'scheduled' : 'paused',
        },
      ],
    );
    final adapter = _RoutesAdapter({listed: list(on: true)});
    final container = containerFor(_service(adapter));
    container.listen(hermesJobsProvider, (_, _) {});
    final jobs = container.read(hermesJobsProvider.notifier);
    await container.read(hermesJobsProvider.future);
    (bool, String?) shown() {
      final job = container.read(hermesJobsProvider).value!.single;
      return (job.enabled, job.state);
    }

    var held = adapter.hold = Completer<void>();
    final off = jobs.setEnabled('job-1', false);
    check(shown()).equals((false, 'paused'));
    await pumpEventQueue();
    await jobs.refreshQuietly();
    container.invalidate(hermesJobsProvider);
    await container.read(hermesJobsProvider.future);
    check(shown()).equals((false, 'paused'));
    adapter.routes[listed] = list(on: false);
    held.complete();
    check(await off).isTrue();
    await pumpEventQueue();
    check(shown()).equals((false, 'paused'));

    adapter.routes[listed] = list(on: true);
    adapter.routes[pause] = (503, <String, Object?>{});
    await jobs.refreshQuietly();
    check(shown()).equals((true, 'scheduled'));
    held = adapter.hold = Completer<void>();
    final refused = check(jobs.setEnabled('job-1', false)).throws<Object>();
    check(shown()).equals((false, 'paused'));
    held.complete();
    await refused;
    check(shown()).equals((true, 'scheduled'));
  });

  test('a job deleted is gone at once, also over a read from before it, and '
      'back in its place where that is refused', () async {
    const listed = 'GET /api/cron/jobs';
    (int, Object?) list(List<String> ids) => (
      200,
      [
        for (final id in ids)
          {'id': id, 'prompt': 'Water', 'schedule': '0 7 * * *'},
      ],
    );
    const delete = 'DELETE /api/cron/jobs/job-1';
    final adapter = _RoutesAdapter({
      listed: list(['job-1', 'job-2']),
      delete: (503, <String, Object?>{}),
    });
    final container = containerFor(_service(adapter));
    container.listen(hermesJobsProvider, (_, _) {});
    final jobs = container.read(hermesJobsProvider.notifier);
    await container.read(hermesJobsProvider.future);
    List<String> shown() => [
      for (final job in container.read(hermesJobsProvider).value!) job.id,
    ];

    var held = adapter.hold = Completer<void>();
    final refused = check(jobs.delete('job-1')).throws<Object>();
    check(shown()).deepEquals(['job-2']);
    held.complete();
    await refused;
    check(shown()).deepEquals(['job-1', 'job-2']);
    await pumpEventQueue();

    adapter.routes[delete] = (200, <String, Object?>{'ok': true});
    held = adapter.hold = Completer<void>();
    final gone = jobs.delete('job-1');
    await pumpEventQueue();
    await jobs.refreshQuietly();
    container.invalidate(hermesJobsProvider);
    await container.read(hermesJobsProvider.future);
    check(shown()).deepEquals(['job-2']);
    adapter.routes[listed] = list(['job-2']);
    held.complete();
    await gone;
    await pumpEventQueue();
    check(shown()).deepEquals(['job-2']);
  });

  test('a job whose switch and then its delete are refused is back as Hermes has '
      'it', () async {
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (
        200,
        [
          {
            'id': 'job-1',
            'prompt': 'Water',
            'schedule': '0 7 * * *',
            'enabled': true,
          },
        ],
      ),
      'DELETE /api/cron/jobs/job-1': (503, <String, Object?>{}),
      'POST /api/cron/jobs/job-1/pause': (503, <String, Object?>{}),
    });
    final container = containerFor(_service(adapter));
    container.listen(hermesJobsProvider, (_, _) {});
    final jobs = container.read(hermesJobsProvider.notifier);
    await container.read(hermesJobsProvider.future);
    final shown = <bool>[];
    container.listen(hermesJobsProvider, (_, next) {
      if (next.value case [final job]) shown.add(job.enabled);
    });
    final held = adapter.hold = Completer<void>();
    final paused = check(jobs.setEnabled('job-1', false)).throws<Object>();
    final kept = check(jobs.delete('job-1')).throws<Object>();
    held.complete();
    await paused;
    await kept;
    check(shown.skip(1)).every((it) => it.isTrue());
  });

  test("a job turned off just before a switch says nothing of the next "
      "connection's", () async {
    _RoutesAdapter gateway() => _RoutesAdapter({
      'GET /api/cron/jobs': (
        200,
        [
          {'id': 'job-1', 'prompt': 'Water', 'schedule': '0 7 * * *'},
        ],
      ),
    });
    final (home, shed) = (gateway(), gateway());
    final onHome = _service(home);
    final onShed = _service(shed, baseUrl: 'https://shed.example');
    final inUse = NotifierProvider<_InUse, HermesDesktopApiService>(
      () => _InUse(onHome),
    );
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesJobsProvider, (_, _) {});
    await container.read(hermesJobsProvider.future);
    bool on() => container.read(hermesJobsProvider).value!.single.enabled;

    final held = home.hold = Completer<void>();
    final off = container
        .read(hermesJobsProvider.notifier)
        .setEnabled('job-1', false);
    check(on()).isFalse();
    container.read(inUse.notifier).use(onShed);
    await container.read(hermesJobsProvider.future);
    check(on()).isTrue();
    final asked = shed.requests.length;
    held.complete();
    await off;
    await pumpEventQueue();
    check(on()).isTrue();
    check(shed.requests).length.equals(asked);
    check(home.requests.map((r) => r.path))
        .contains('/api/cron/jobs/job-1/pause');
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

  test('a Stop after one for a run nobody named goes by a list just '
      'read', () async {
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (503, <String, Object?>{}),
      _cancel: (200, {'cancelled': true}),
    });
    final jobs = containerFor(_service(adapter)).read(
      hermesJobsProvider.notifier,
    );
    int cancels() =>
        adapter.requests.where((r) => r.path.endsWith('/cancel')).length;
    await jobs.stopRun('job-1');
    check(cancels()).equals(1);

    // The row has learned its run since.
    await check(jobs.stopRun('job-1', run: 'exec-1'))
        .throws<HermesJobStopUncheckedException>();
    check(cancels()).equals(1);
    adapter.routes['GET /api/cron/jobs'] = (
      200,
      [
        {
          'id': 'job-1',
          'prompt': 'Water',
          'schedule': '0 7 * * *',
          'latest_execution': {'id': 'exec-1', 'status': 'running'},
        },
      ],
    );
    check((await jobs.stopRun('job-1', run: 'exec-1')).cancelled).isTrue();
    check(cancels()).equals(2);
  });

  test('a Stop answered after a Run Now is no Stop of the run it '
      'started', () async {
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (503, <String, Object?>{}),
      _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
    });
    final jobs = containerFor(_service(adapter)).read(
      hermesJobsProvider.notifier,
    );
    int cancels() =>
        adapter.requests.where((r) => r.path.endsWith('/cancel')).length;
    await pumpEventQueue();

    final held = adapter.hold = Completer<void>();
    final first = jobs.stopRun('job-1');
    await pumpEventQueue();
    check(cancels()).equals(1);
    await jobs.runNow('job-1');
    held.complete();
    check((await first).cancelled).isTrue();

    await jobs.stopRun('job-1');
    check(cancels()).equals(2);
  });

  // Two gateways may name an agent, and its runs, alike.
  for (final (name, late) in [
    ('taken before', false),
    ('answered after', true),
  ]) {
    test("a Stop $name a switch is no Stop of the next connection's", () async {
      _RoutesAdapter gateway() => _RoutesAdapter({
        'GET /api/cron/jobs': (503, <String, Object?>{}),
        _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
      });
      int cancels(_RoutesAdapter adapter) =>
          adapter.requests.where((r) => r.path.endsWith('/cancel')).length;
      final (home, shed) = (gateway(), gateway());
      final onHome = _service(home);
      final onShed = _service(shed, baseUrl: 'https://shed.example');
      final inUse = NotifierProvider<_InUse, HermesDesktopApiService>(
        () => _InUse(onHome),
      );
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hermesJobsProvider, (_, _) {});
      final jobs = container.read(hermesJobsProvider.notifier);
      await pumpEventQueue();

      final held = late ? home.hold = Completer<void>() : null;
      final first = jobs.stopRun('job-1');
      await pumpEventQueue();
      if (!late) await first;
      container.read(inUse.notifier).use(onShed);
      await pumpEventQueue();
      held?.complete();
      await first;
      check(cancels(home)).equals(1);

      // No list names its run yet, so this Stop is sent, as any first one.
      await jobs.stopRun('job-1');
      check(cancels(shed)).equals(1);

      // Back on the first, its Stop is known still.
      container.read(inUse.notifier).use(onHome);
      await pumpEventQueue();
      await check(jobs.stopRun('job-1'))
          .throws<HermesJobStopUncheckedException>();
      check(cancels(home)).equals(1);
    });
  }
}
