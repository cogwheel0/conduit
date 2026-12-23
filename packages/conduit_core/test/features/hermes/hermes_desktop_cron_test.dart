import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/models/hermes_mcp.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_job_stop.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

typedef _Request = ({String method, String path, Map<String, String> query});

/// Answers dashboard REST requests from a `METHOD /path` table and records
/// each request with its JSON body.
final class _RoutesAdapter implements HttpClientAdapter {
  _RoutesAdapter([Map<String, (int, Object?)>? routes]) : routes = routes ?? {};

  final Map<String, (int, Object?)> routes;
  final requests = <_Request>[];
  final bodies = <String, Object?>{};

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
      requests.add((
        method: options.method,
        path: options.uri.path,
        query: options.uri.queryParameters,
      ));
      bodies[key] = options.data;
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

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A dashboard sign-in's bridge that records which requests were urgent.
final class _UrgencyBridge implements HermesDashboardBridge {
  final urgent = <String, bool>{};

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    this.urgent['$method ${url.path}'] = urgent;
    return url.path.endsWith('/cancel')
        ? (status: 200, body: '{"cancelled":true,"execution_id":"exec-1"}')
        : (status: 200, body: '{}');
  }

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

/// A dashboard sign-in's request queue: requests run one at a time, the
/// first trigger holds it until [release], and urgent ones skip it.
final class _QueueBridge implements HermesDashboardBridge {
  final sent = <String>[];
  final _gate = Completer<void>();

  /// What a cancel answers; null: whether its job's trigger was sent.
  bool? cancels;

  /// When set, a cancel fails with it instead.
  Object? cancelError;
  Future<void> _tail = Future<void>.value();

  void release() => _gate.complete();

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) {
    Future<({int status, String body})> send() async {
      if (beforeSend?.call() == false) {
        throw const HermesDashboardRequestWithdrawn();
      }
      sent.add('$method ${url.path}');
      if (url.path.endsWith('/cancel') && cancelError != null) {
        throw cancelError!;
      }
      if (url.path.endsWith('/cancel')) {
        // Only a run Hermes was sent is live.
        final live =
            cancels ??
            sent.contains(
              'POST ${url.path.replaceFirst('/cancel', '/trigger')}',
            );
        return (
          status: 200,
          body: live
              ? '{"cancelled":true,"execution_id":"exec-1"}'
              : '{"cancelled":false}',
        );
      }
      await _gate.future;
      return (status: 200, body: '{}');
    }

    if (urgent) return send();
    final result = _tail.then((_) => send());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

/// Switches the connection a container's providers read.
final class _Connection extends Notifier<HermesBackendService?> {
  _Connection(this.initial);

  final HermesBackendService initial;

  @override
  HermesBackendService? build() => initial;

  void use(HermesBackendService service) => state = service;
}

/// A gateway socket that answers every request: [results] by method, else an
/// empty object; [errors] by method as JSON-RPC errors; never [silent] ones.
final class _Gateway {
  _Gateway({
    this.results = const {},
    this.errors = const {},
    this.silent = const {},
  }) {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': {}},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      sent.add(frame);
      final id = frame['id'];
      if (id == null) return;
      final method = frame['method']?.toString() ?? '';
      if (silent.contains(method)) return;
      final error = errors[method];
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            if (error != null)
              'error': error
            else
              'result': results[method] ?? {},
          }),
        ),
      );
    });
  }

  final Map<String, Object?> results;
  final Map<String, Map<String, Object?>> errors;
  final Set<String> silent;
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <Map<String, dynamic>>[];

  Iterable<Map<String, dynamic>> calls(String method) =>
      sent.where((frame) => frame['method'] == method);
}

HermesDesktopApiService _service(_RoutesAdapter adapter, [_Gateway? gateway]) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopProfile: 'ops',
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = adapter,
    rpc: gateway == null
        ? null
        : HermesDesktopRpcClient(
            channelFactory: (_, _, {httpClient}) => gateway.channel,
          ),
  );
  addTearDown(service.close);
  if (gateway != null) addTearDown(gateway.incoming.close);
  return service;
}

const _cancel = 'POST /api/cron/jobs/job-1/cancel';

Future<List<HermesJob>> _listed(HermesDesktopApiService service) async => [
  for (final row in await service.listJobs(live: true)) HermesJob.fromJson(row)!,
];

void main() {
  test('a new job sends its delivery and only an explicit policy', () async {
    final adapter = _RoutesAdapter({
      'POST /api/cron/jobs': (200, {'id': 'job-1'}),
    });
    final service = _service(adapter);

    await service.createJob(
      name: 'Digest',
      prompt: 'Summarize the notes',
      schedule: '0 7 * * *',
    );
    check(adapter.bodies['POST /api/cron/jobs']).isA<Map>().deepEquals({
      'name': 'Digest',
      'prompt': 'Summarize the notes',
      'schedule': '0 7 * * *',
      'deliver': 'local',
    });

    await service.createJob(
      name: 'Digest',
      prompt: 'Summarize the notes',
      schedule: '0 7 * * *',
      deliver: 'telegram,room:standup@ops',
      catchUp: HermesJobCatchUp.skip,
    );
    check(adapter.bodies['POST /api/cron/jobs']).isA<Map>().deepEquals({
      'name': 'Digest',
      'prompt': 'Summarize the notes',
      'schedule': '0 7 * * *',
      'deliver': 'telegram,room:standup@ops',
      'catch_up': false,
    });
    check(adapter.requests.last.query).deepEquals({'profile': 'ops'});
  });

  test('a change merged with a job reads it again, never from the list '
      'read before', () async {
    Map<String, Object?> job(String deliver) => {
      'id': 'job-1',
      'name': 'Digest',
      'prompt': 'Summarize the notes',
      'schedule': '0 7 * * *',
      'enabled': true,
      'deliver': deliver,
    };
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (200, [job('local')]),
    });
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(_service(adapter)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesJobsProvider, (_, _) {});
    final listed = await container.read(hermesJobsProvider.future);
    check(listed.single.deliveryTarget).equals('local');
    final jobs = container.read(hermesJobsProvider.notifier);

    // Another device turned Notify Me on since the list was read.
    adapter.routes['GET /api/cron/jobs'] = (200, [job('local,conduit')]);
    check((await jobs.current('job-1')).deliveryTarget).equals('local,conduit');

    adapter.routes['GET /api/cron/jobs'] = (200, <Object>[]);
    await check(jobs.current('job-1')).throws<HermesJobNotFoundException>();

    adapter.routes['GET /api/cron/jobs'] = (500, {'detail': 'busy'});
    await check(jobs.current('job-1')).throws<DioException>(
      (e) => e.has((e) => e.response?.statusCode, 'status').equals(500),
    );
    check(adapter.requests.where((r) => r.method != 'GET')).isEmpty();
  });

  // Hermes 1.0 removed its MCP catalog: the dashboard's read answers no
  // entries at all, where an older one listed every server it bundles.
  test('a Hermes without an MCP catalog says so; one whose catalog is all '
      'added lists nothing to add', () async {
    final adapter = _RoutesAdapter({
      'GET /api/mcp/catalog': (200, {'entries': [], 'diagnostics': []}),
    });
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
      dio: Dio()..httpClientAdapter = adapter,
      rpc: HermesDesktopRpcClient(
        channelFactory: (_, _, {httpClient}) =>
            throw StateError('No gateway in this test.'),
      ),
    );
    addTearDown(service.close);

    check(await service.mcpCatalog()).isNull();

    adapter.routes['GET /api/mcp/catalog'] = (
      200,
      {
        'entries': [
          {'name': 'tide_charts', 'installed': true},
        ],
      },
    );
    check(await service.mcpCatalog()).isNotNull().isEmpty();
  });

  test('an install Hermes accepted is made even when the reload after it '
      'fails; a refused one is not', () async {
    final adapter = _RoutesAdapter({
      'POST /api/mcp/catalog/install': (200, {'background': true}),
    });
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
      dio: Dio()..httpClientAdapter = adapter,
      rpc: HermesDesktopRpcClient(
        channelFactory: (_, _, {httpClient}) =>
            throw StateError('No gateway in this test.'),
      ),
    );
    addTearDown(service.close);
    const entry = HermesMcpCatalogEntry(
      name: 'tide_charts',
      description: 'Tide tables',
      installed: false,
      fromDashboard: true,
    );

    check(await service.addMcpCatalogEntry(entry)).isTrue();

    // Made at once: made, with nothing still installing.
    adapter.routes['POST /api/mcp/catalog/install'] = (200, {'ok': true});
    check(await service.addMcpCatalogEntry(entry)).isFalse();

    // Refused by Hermes: an Add that failed.
    adapter.routes['POST /api/mcp/catalog/install'] = (
      400,
      {'detail': 'unknown entry'},
    );
    await check(service.addMcpCatalogEntry(entry)).throws<Object>();
  });

  test('an edit sends only the delivery and policy it changes', () async {
    final adapter = _RoutesAdapter();
    final service = _service(adapter);
    const key = 'PUT /api/cron/jobs/job-1';

    await service.updateJob('job-1', name: 'Renamed');
    check(adapter.bodies[key]).isA<Map>().deepEquals({
      'updates': {'name': 'Renamed'},
    });

    await service.updateJob(
      'job-1',
      deliver: 'bot-chat:research',
      catchUp: HermesJobCatchUp.hermesDefault,
    );
    check(adapter.bodies[key]).isA<Map>().deepEquals({
      'updates': {'deliver': 'bot-chat:research', 'catch_up': null},
    });

    await service.updateJob('job-1', catchUp: HermesJobCatchUp.runOnce);
    check(adapter.bodies[key]).isA<Map>().deepEquals({
      'updates': {'catch_up': true},
    });
  });

  test('a token sign-in\'s Run now is sent at once, and a failed Stop '
      'says so', () async {
    final adapter = _RoutesAdapter({
      'POST /api/cron/jobs/job-1/trigger': (200, {'ok': true}),
      _cancel: (500, {'detail': 'busy'}),
    });
    final service = _service(adapter);
    await service.listJobs();

    // The trigger is on its way (sent, not yet answered) when Stop fails.
    final held = adapter.hold = Completer<void>();
    final run = service.runJob('job-1');
    await pumpEventQueue();
    check(
      adapter.requests.map((r) => r.path),
    ).contains('/api/cron/jobs/job-1/trigger');

    await check(service.stopJobRun('job-1')).throws<Object>();
    held.complete();
    await run;
  });

  test('stop reads the attempt Hermes cancelled', () async {
    final adapter = _RoutesAdapter({
      _cancel: (
        200,
        {
          'success': true,
          'cancelled': true,
          'execution_id': 'exec-7',
          'job_id': 'job-1',
        },
      ),
    });

    final result = await _service(adapter).stopJobRun('job-1');

    check(result.cancelled).isTrue();
    check(result.executionId).equals('exec-7');
    check(adapter.requests.single)
      ..has((r) => r.method, 'method').equals('POST')
      ..has((r) => r.path, 'path').equals('/api/cron/jobs/job-1/cancel')
      ..has((r) => r.query, 'query').deepEquals({'profile': 'ops'});
  });

  test('a live job list skips the queue a Run now holds', () async {
    final bridge = _UrgencyBridge();
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);
    final container = ProviderContainer(
      overrides: [hermesApiServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    container.listen(hermesJobsProvider, (_, _) {});

    await container.read(hermesJobsProvider.future);
    check(bridge.urgent['GET /api/cron/jobs']).equals(false);
    await container.read(hermesJobsProvider.notifier).refreshQuietly();
    check(bridge.urgent['GET /api/cron/jobs']).equals(true);
  });

  test('a dashboard sign-in sends Stop ahead of a waiting Run now', () async {
    final bridge = _UrgencyBridge();
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    await service.runJob('job-1');
    final result = await service.stopJobRun('job-1');

    check(result.executionId).equals('exec-1');
    check(bridge.urgent).deepEquals({
      'POST /api/cron/jobs/job-1/trigger': false,
      'POST /api/cron/jobs/job-1/cancel': true,
    });
  });

  test('a Stop withdraws a Run now still waiting in the queue', () async {
    final bridge = _QueueBridge();
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    // Job A's run holds the queue; job B's Run now waits behind it.
    final runA = service.runJob('job-a');
    // Ended at once, not once job A's run lets the queue move: until then
    // its card stayed busy.
    final runB = check(
      service.runJob('job-b').timeout(const Duration(seconds: 2)),
    ).throws<HermesDashboardRequestWithdrawn>();
    await pumpEventQueue();
    final stop = await service.stopJobRun('job-b');

    check(stop)
      ..has((r) => r.cancelled, 'cancelled').isTrue()
      ..has((r) => r.beforeStart, 'beforeStart').isTrue();
    await runB;
    bridge.release();
    await runA;
    check(bridge.sent).deepEquals([
      'POST /api/cron/jobs/job-a/trigger',
      'POST /api/cron/jobs/job-b/cancel',
    ]);
  });

  // Run now chosen again for the same job (a card opened again while the
  // first waited): the Stop withdrew only the newer one, said the job
  // stopped before starting, and the older one was sent after it.
  test('a Stop withdraws every Run now of the job still queued', () async {
    final bridge = _QueueBridge();
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    final runA = service.runJob('job-a');
    final first = check(
      service.runJob('job-b'),
    ).throws<HermesDashboardRequestWithdrawn>();
    final second = check(
      service.runJob('job-b'),
    ).throws<HermesDashboardRequestWithdrawn>();
    await pumpEventQueue();
    final stop = await service.stopJobRun('job-b');
    await first;
    await second;
    bridge.release();
    await runA;

    check(stop)
      ..has((r) => r.cancelled, 'cancelled').isTrue()
      ..has((r) => r.beforeStart, 'beforeStart').isTrue();
    check(bridge.sent).deepEquals([
      'POST /api/cron/jobs/job-a/trigger',
      'POST /api/cron/jobs/job-b/cancel',
    ]);
  });

  // Withdrawn already, the job could not run, but a cancel that failed
  // without an HTTP status reported the Stop as failed.
  test('a withdrawn Run now reads stopped however its cancel fails',
      () async {
    final bridge = _QueueBridge()
      ..cancelError = StateError('Hermes dashboard sign-in expired.');
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    final runA = service.runJob('job-a');
    final runB = check(
      service.runJob('job-b'),
    ).throws<HermesDashboardRequestWithdrawn>();
    await pumpEventQueue();
    final stop = await service.stopJobRun('job-b');
    await runB;
    bridge.release();
    await runA;

    check(stop)
      ..has((r) => r.cancelled, 'cancelled').isTrue()
      ..has((r) => r.beforeStart, 'beforeStart').isTrue();
  });

  test('a Stop of a Run now already sent cancels it on Hermes', () async {
    final bridge = _QueueBridge();
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    final run = service.runJob('job-a');
    await pumpEventQueue();
    final stop = await service.stopJobRun('job-a');
    bridge.release();
    await run;

    check(stop.beforeStart).isFalse();
    check(stop.executionId).equals('exec-1');
  });

  test('a sent Run now that already ended has nothing to stop', () async {
    final bridge = _QueueBridge()..cancels = false;
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);

    final run = service.runJob('job-a');
    await pumpEventQueue();
    final stop = await service.stopJobRun('job-a');
    bridge.release();
    await run;

    check(stop)
      ..has((r) => r.cancelled, 'cancelled').isFalse()
      ..has((r) => r.beforeStart, 'beforeStart').isFalse();
  });

  test('a Stop makes a poll read before it stale', () async {
    Map<String, Object?> job(String status) => {
      'id': 'job-1',
      'prompt': 'Summarize the notes',
      'schedule': '0 7 * * *',
      'latest_execution': {'id': 'exec-1', 'status': status},
    };
    final adapter = _RoutesAdapter({
      'GET /api/cron/jobs': (200, [job('running')]),
      _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
    });
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(_service(adapter)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesJobsProvider, (_, _) {});
    await container.read(hermesJobsProvider.future);
    final jobs = container.read(hermesJobsProvider.notifier);

    // A poll reads the running job; the Stop is answered before it.
    final held = adapter.hold = Completer<void>();
    final stale = jobs.refreshQuietly();
    await pumpEventQueue();
    await jobs.stopRun('job-1');
    adapter.routes['GET /api/cron/jobs'] = (200, [job('cancelled')]);
    held.complete();

    // Read again: the list from before the Stop would say it runs still.
    check((await stale)!.single.runInFlight).isFalse();
  });

  // Hermes stops whichever run of the job is live.
  for (final (:name, :shown, :list, :sent) in [
    (name: 'the run shown', shown: 'exec-1', list: 'exec-1', sent: true),
    (name: 'another run', shown: 'exec-1', list: 'exec-2', sent: false),
    (name: 'no run any more', shown: 'exec-1', list: 'ended', sent: false),
    (name: 'a run its ledger lost', shown: 'exec-1', list: '', sent: true),
    (name: 'a run not known', shown: 'exec-1', list: null, sent: true),
    (name: 'a run never shown by id', shown: null, list: 'exec-2', sent: true),
  ]) {
    test('a Stop while $name is live is ${sent ? '' : 'not '}sent', () async {
      final adapter = _RoutesAdapter({
        'GET /api/cron/jobs': list == null
            ? (503, <String, Object?>{})
            : (
                200,
                [
                  {
                    'id': 'job-1',
                    'prompt': 'Summarize the notes',
                    'schedule': '0 7 * * *',
                    'latest_execution': switch (list) {
                      '' => null,
                      'ended' => {'id': 'exec-1', 'status': 'completed'},
                      _ => {'id': list, 'status': 'running'},
                    },
                  },
                ],
              ),
        _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
      });

      final service = _service(adapter);
      final result = await stopShownHermesJobRun(
        service,
        'job-1',
        run: shown,
        readJobs: () => _listed(service),
      );

      check(adapter.requests.any((r) => r.path.endsWith('/cancel')))
          .equals(sent);
      check(result.endedBefore).equals(!sent);
    });
  }

  test('a Stop does not wait for a list that never comes', () {
    fakeAsync((async) {
      final adapter = _RoutesAdapter({
        _cancel: (200, {'cancelled': true, 'execution_id': 'exec-1'}),
      })..hold = Completer<void>();
      HermesJobStopResult? result;
      final service = _service(adapter);
      unawaited(
        stopShownHermesJobRun(
          service,
          'job-1',
          run: 'exec-1',
          readJobs: () => _listed(service),
        ).then((value) => result = value),
      );

      async.elapse(kHermesStopListWait);

      check(result?.cancelled).equals(true);
    });
  });

  test('stop with nothing in flight says so', () async {
    final adapter = _RoutesAdapter({
      _cancel: (200, {'success': true, 'cancelled': false}),
    });

    final result = await _service(adapter).stopJobRun('job-1');

    check(result.cancelled).isFalse();
    check(result.executionId).isNull();
  });

  test('a dashboard without the cancel route asks for an update', () async {
    for (final reply in [
      (405, {'detail': 'Method Not Allowed'}),
      (404, {'detail': 'Not Found'}),
    ]) {
      final service = _service(_RoutesAdapter({_cancel: reply}));

      await check(
        service.stopJobRun('job-1'),
      ).throws<HermesJobStopUnsupportedException>();
    }
  });

  test('stopping a job that is gone is a failure, not an update', () async {
    final service = _service(
      _RoutesAdapter({
        _cancel: (404, {'detail': 'Job not found'}),
      }),
    );

    await check(service.stopJobRun('job-1')).throws<
      HermesDesktopHttpException
    >((error) => error.has((e) => e.status, 'status').equals(404));
  });

  test('delivery targets come from the dashboard', () async {
    final adapter = _RoutesAdapter({
      'GET /api/cron/delivery-targets': (
        200,
        {
          'targets': [
            {'id': 'local', 'name': 'Local (save only)'},
            {'id': 'slack', 'name': 'Slack', 'home_target_set': false},
          ],
        },
      ),
    });

    final targets = await _service(adapter).listJobDeliveryTargets();

    check(targets.map((t) => t['id']).toList()).deepEquals(['local', 'slack']);
    check(adapter.requests.single.query).deepEquals({'profile': 'ops'});
  });

  group('rooms', () {
    test('are listed over groups.list, page by page', () async {
      var page = 0;
      final gateway = _Gateway();
      when(() => gateway.sink.add(any())).thenAnswer((invocation) {
        final frame = Map<String, dynamic>.from(
          jsonDecode(invocation.positionalArguments.single as String) as Map,
        );
        gateway.sent.add(frame);
        final id = frame['id'];
        if (id == null) return;
        final result = frame['method'] == 'groups.list'
            ? (page++ == 0
                  ? {
                      'rooms': [
                        {'room_id': 'standup', 'name': 'Daily standup'},
                        {'room_id': '', 'name': 'Broken'},
                      ],
                      'next_offset': 100,
                    }
                  : {
                      'rooms': [
                        {'room_id': 'retro', 'name': 'Retro'},
                      ],
                      'next_offset': null,
                    })
            : <String, Object?>{};
        scheduleMicrotask(
          () => gateway.incoming.add(
            jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
          ),
        );
      });

      final rooms = await _service(_RoutesAdapter(), gateway).listRooms();

      check(rooms.map((room) => room.id).toList())
          .deepEquals(['standup', 'retro']);
      final calls = gateway.calls('groups.list').toList();
      check(calls.length).equals(2);
      check(calls.first['params'] as Map).deepEquals({
        'profile': 'ops',
        'include_disbanded': false,
        'limit': 100,
        'offset': 0,
      });
      check((calls.last['params'] as Map)['offset']).equals(100);
    });

    test('are empty on a gateway without them', () async {
      for (final code in [-32601, 4000]) {
        final gateway = _Gateway(
          errors: {
            'groups.list': {'code': code, 'message': 'unsupported'},
          },
        );

        final rooms = await _service(_RoutesAdapter(), gateway).listRooms();

        check(rooms).isEmpty();
      }
    });
  });

  group('jobs controller', () {
    ProviderContainer containerFor(HermesDesktopApiService service) {
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('creates and edits with delivery and policy', () async {
      final adapter = _RoutesAdapter({
        'POST /api/cron/jobs': (200, {'id': 'job-1'}),
      });
      final jobs = containerFor(_service(adapter)).read(
        hermesJobsProvider.notifier,
      );

      await jobs.create(
        name: 'Digest',
        prompt: 'Summarize the notes',
        schedule: '0 7 * * *',
        deliver: 'slack',
        catchUp: HermesJobCatchUp.runOnce,
      );
      check(
        (adapter.bodies['POST /api/cron/jobs'] as Map)['deliver'],
      ).equals('slack');
      check(
        (adapter.bodies['POST /api/cron/jobs'] as Map)['catch_up'],
      ).equals(true);

      await jobs.edit('job-1', name: 'Renamed');
      check(adapter.bodies['PUT /api/cron/jobs/job-1']).isA<Map>().deepEquals({
        'updates': {'name': 'Renamed'},
      });
    });

    test('stop is unsupported on the API server', () async {
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(
            HermesApiService(
              config: const HermesConfig(
                enabled: true,
                baseUrl: 'https://hermes.example',
                apiKey: 'synthetic-key',
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await check(
        container.read(hermesJobsProvider.notifier).stopRun('job-1'),
      ).throws<HermesJobStopUnsupportedException>();
      check(
        await container.read(hermesJobDeliveryOptionsProvider.future),
      ).isNull();
    });

    for (final (what, route, read) in [
      (
        'jobs',
        'GET /api/cron/jobs',
        (ProviderContainer container) =>
            container.listen(hermesJobsProvider.future, (_, _) {}).read(),
      ),
      (
        "a job's runs",
        'GET /api/cron/jobs/job-1/runs',
        (ProviderContainer container) => container
            .listen(hermesJobRunsProvider('job-1').future, (_, _) {})
            .read(),
      ),
    ]) {
      test('$what that cannot be read say so at once, with one request', () {
        fakeAsync((async) {
          final adapter = _RoutesAdapter({route: (503, <String, Object?>{})});
          final container = containerFor(_service(adapter));
          Object? failure;
          read(container).then<void>(
            (_) {},
            onError: (Object error) => failure = error,
          );
          async.elapse(const Duration(milliseconds: 100));
          check(failure).isNotNull();
          final asked = adapter.requests.length;
          check(asked).isGreaterThan(0);

          // Riverpod's own retries would be done by now.
          async.elapse(const Duration(seconds: 14));
          check(adapter.requests).length.equals(asked);
        });
      });
    }

    test('quiet refresh replaces the list without a loading state', () async {
      final adapter = _RoutesAdapter();
      final container = containerFor(_service(adapter));
      await container.read(hermesJobsProvider.future);
      adapter.routes['GET /api/cron/jobs'] = (
        200,
        [
          {
            'id': 'job-1',
            'prompt': 'Summarize the notes',
            'schedule': '0 7 * * *',
            'latest_execution': {'id': 'exec-1', 'status': 'running'},
          },
        ],
      );
      final states = <AsyncValue<List<HermesJob>>>[];
      container.listen(hermesJobsProvider, (_, next) => states.add(next));

      final jobs = await container
          .read(hermesJobsProvider.notifier)
          .refreshQuietly();

      check(jobs).isNotNull().length.equals(1);
      check(jobs!.single.runInFlight).isTrue();
      check(states.map((s) => s.isLoading)).every((s) => s.isFalse());
    });

    test('a quiet refresh never shares a request of the previous '
        'connection', () async {
      Map<String, Object?> job(String id) => {
        'id': id,
        'prompt': 'Summarize the notes',
        'schedule': '0 7 * * *',
      };
      final adapterA = _RoutesAdapter({
        'GET /api/cron/jobs': (200, [job('job-a')]),
      });
      final adapterB = _RoutesAdapter({
        'GET /api/cron/jobs': (200, [job('job-b')]),
      });
      final serviceA = _service(adapterA);
      final serviceB = _service(adapterB);
      final connection = NotifierProvider<_Connection, HermesBackendService?>(
        () => _Connection(serviceA),
      );
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => ref.watch(connection)),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hermesJobsProvider, (_, _) {});
      await container.read(hermesJobsProvider.future);
      final jobs = container.read(hermesJobsProvider.notifier);

      // A's refresh is still waiting when the user switches to B.
      final held = adapterA.hold = Completer<void>();
      final staleRefresh = jobs.refreshQuietly();
      await pumpEventQueue();
      container.read(connection.notifier).use(serviceB);
      await container.read(hermesJobsProvider.future);

      final fresh = jobs.refreshQuietly();
      held.complete();
      check(await fresh).isNotNull().single.has((j) => j.id, 'id').equals(
        'job-b',
      );
      check(await staleRefresh).isNull();
      check(
        container.read(hermesJobsProvider).value!.map((j) => j.id),
      ).deepEquals(['job-b']);
    });

    for (final (:name, :read) in <({
      String name,
      Future<Object?> Function(HermesJobsController jobs) read,
    })>[
      (name: 'a quiet refresh', read: (jobs) => jobs.refreshQuietly()),
      // It has ended since: held back by the list it reads.
      (name: "a Stop's list", read: (jobs) => jobs.stopRun('job-2', run: 'x')),
    ]) {
      test('$name read before a delete does not bring it back', () async {
        Map<String, Object?> job(String id) => {
          'id': id,
          'prompt': 'Summarize the notes',
          'schedule': '0 7 * * *',
          'latest_execution': {'id': 'x', 'status': 'completed'},
        };
        final adapter = _RoutesAdapter({
          'GET /api/cron/jobs': (200, [job('job-1'), job('job-2')]),
        });
        final container = containerFor(_service(adapter));
        container.listen(hermesJobsProvider, (_, _) {});
        await container.read(hermesJobsProvider.future);
        final jobs = container.read(hermesJobsProvider.notifier);

        // The list is read, then the delete lands before it answers.
        final held = adapter.hold = Completer<void>();
        final stale = read(jobs);
        await pumpEventQueue();
        adapter.hold = null;
        adapter.routes['GET /api/cron/jobs'] = (200, [job('job-2')]);
        await jobs.delete('job-1');
        await container.read(hermesJobsProvider.future);
        held.complete();

        switch (await stale) {
          case HermesJobStopResult(:final endedBefore):
            check(endedBefore).isTrue();
          case final jobs:
            check((jobs! as List<HermesJob>).map((j) => j.id)).deepEquals([
              'job-2',
            ]);
        }
        check(
          container.read(hermesJobsProvider).value!.map((j) => j.id),
        ).deepEquals(['job-2']);
      });
    }

    test('a Stop whose list comes late goes by a newer one', () async {
      (int, Object?) list(String run) => (
        200,
        [
          {
            'id': 'job-1',
            'prompt': 'Summarize the notes',
            'schedule': '0 7 * * *',
            'latest_execution': {'id': run, 'status': 'running'},
          },
        ],
      );
      final adapter = _RoutesAdapter({
        'GET /api/cron/jobs': list('run-1'),
        'PUT /api/cron/jobs/job-1': (200, <String, Object?>{}),
        _cancel: (200, {'cancelled': true, 'execution_id': 'run-2'}),
      });
      final container = containerFor(_service(adapter));
      container.listen(hermesJobsProvider, (_, _) {});
      await container.read(hermesJobsProvider.future);
      final jobs = container.read(hermesJobsProvider.notifier);

      // Asked while run-1 is live; an edit and the list after it, which
      // shows run-2, are done before it is answered.
      final held = adapter.hold = Completer<void>();
      final stopping = jobs.stopRun('job-1', run: 'run-1');
      await pumpEventQueue();
      adapter.routes['GET /api/cron/jobs'] = list('run-2');
      await jobs.edit('job-1', name: 'Digest');
      await container.read(hermesJobsProvider.future);
      held.complete();

      check((await stopping).endedBefore).isTrue();
      check(adapter.requests.any((r) => r.path.endsWith('/cancel'))).isFalse();
    });

    test('a failed bot lookup is asked for again', () {
      fakeAsync((async) {
        final adapter = _RoutesAdapter({
          'GET /api/cron/delivery-targets': (
            200,
            {
              'targets': [
                {'id': 'bot-chat:research', 'name': 'Bot Chat (research)'},
              ],
            },
          ),
        });
        final errors = <String, Map<String, Object?>>{
          'profiles.list': {'code': -32000, 'message': 'busy'},
        };
        final gateway = _Gateway(
          errors: errors,
          results: {
            'profiles.list': {
              'bot_mode_protocol': true,
              'profiles': [
                {
                  'name': 'research',
                  'ui_meta': {
                    'hermes-bots': {'title': 'Research'},
                  },
                },
              ],
            },
          },
        );
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(
              _service(adapter, gateway),
            ),
            // The sidebar's roster answers a failure with no bots; the
            // picker must not rely on it.
            hermesBotsProvider.overrideWith((ref) async => const []),
          ],
        );
        addTearDown(container.dispose);
        HermesDeliveryOptions? options;
        final subscription = container.listen(
          hermesJobDeliveryOptionsProvider,
          (_, next) => options = next.asData?.value ?? options,
        );
        async.flushMicrotasks();
        check(options?.optionFor('bot-chat:research')?.name).not(
          (it) => it.equals('Research'),
        );

        errors.clear();
        async.elapse(kHermesDeliveryRetryDelay);
        async.flushMicrotasks();
        check(options?.optionFor('bot-chat:research')?.name).equals('Research');
        subscription.close();
      });
    });

    test('a stalled bot lookup is asked for again', () {
      fakeAsync((async) {
        final adapter = _RoutesAdapter({
          'GET /api/cron/delivery-targets': (200, {'targets': <Object>[]}),
        });
        // The gateway never answers profiles.list.
        final gateway = _Gateway(silent: {'profiles.list'});
        final container = containerFor(_service(adapter, gateway));
        HermesDeliveryOptions? options;
        final subscription = container.listen(
          hermesJobDeliveryOptionsProvider,
          (_, next) => options = next.asData?.value ?? options,
        );
        async.elapse(const Duration(seconds: 11));
        check(options).isNotNull();
        final lookups = gateway.calls('profiles.list').length;

        async.elapse(kHermesDeliveryRetryDelay);
        async.flushMicrotasks();
        check(gateway.calls('profiles.list').length).isGreaterThan(lookups);
        subscription.close();
      });
    });

    test('a delivery list that stalls is not waited for', () {
      fakeAsync((async) {
        final adapter = _RoutesAdapter({
          'GET /api/cron/delivery-targets': (
            200,
            {
              'targets': [
                {'id': 'slack', 'name': 'Slack', 'home_target_set': true},
              ],
            },
          ),
        });
        // The gateway never answers groups.list.
        final gateway = _Gateway(silent: {'groups.list'});
        final container = containerFor(_service(adapter, gateway));
        HermesDeliveryOptions? options;
        final subscription = container.listen(
          hermesJobDeliveryOptionsProvider,
          (_, next) => options = next.asData?.value ?? options,
        );
        async.elapse(const Duration(seconds: 11));

        check(options).isNotNull().has(
          (o) => o.options.map((option) => option.target).toList(),
          'targets',
        ).deepEquals(['local', 'slack']);
        final listsBefore = gateway.calls('groups.list').length;

        // The list that timed out is asked for again later.
        async.elapse(kHermesDeliveryRetryDelay);
        async.flushMicrotasks();
        check(gateway.calls('groups.list').length).isGreaterThan(listsBefore);
        subscription.close();
      });
    });

    test('delivery options combine targets, bots, and rooms', () async {
      final adapter = _RoutesAdapter({
        'GET /api/cron/delivery-targets': (
          200,
          {
            'targets': [
              {'id': 'local', 'name': 'Local (save only)'},
              {'id': 'slack', 'name': 'Slack', 'home_target_set': true},
              {'id': 'bot-chat:research', 'name': 'Bot Chat (research)'},
            ],
          },
        ),
      });
      final gateway = _Gateway(
        results: {
          'profiles.list': {
            'bot_mode_protocol': true,
            'profiles': [
              {
                'name': 'research',
                'ui_meta': {
                  'hermes-bots': {'title': 'Research'},
                },
              },
            ],
          },
          'groups.list': {
            'rooms': [
              {'room_id': 'standup', 'name': 'Daily standup'},
            ],
          },
        },
      );
      final container = containerFor(_service(adapter, gateway));

      final options = await container.read(
        hermesJobDeliveryOptionsProvider.future,
      );

      check(options).isNotNull();
      check(options!.options.map((o) => o.target).toList()).deepEquals([
        'local',
        'slack',
        'bot-chat:research',
        'room:standup@ops',
      ]);
      check(options.optionFor('bot-chat:research')!.name).equals('Research');
      check(options.optionFor('room:standup@ops')!.kind)
          .equals(HermesDeliveryKind.room);
    });
  });
}
