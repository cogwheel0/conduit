import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReadyProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/connectivity_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  setUp(ConnectivityService.debugResetTrafficSignals);

  /// The account's server gone, with the network up: the service has probed
  /// it three times, failed each time, and marked it offline.
  ({ConnectivityService service, _Server server, AppDatabase db}) serverGone(
    FakeAsync async, {
    Random? random,
    String url = 'https://server.example',
  }) {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final server = _Server();
    final dio = Dio()..httpClientAdapter = server;
    final network = _Network();
    addTearDown(network.dispose);
    final container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith(
          (_) async => ServerConfig(id: 'server', name: 'Server', url: url),
        ),
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(db),
      ],
    );
    addTearDown(container.dispose);
    unawaited(container.read(activeServerProvider.future));
    async.flushMicrotasks();
    final serviceProvider = Provider<ConnectivityService>((ref) {
      final service = ConnectivityService(
        dio,
        ref,
        network,
        false,
        FakeAppLifecycle(),
        random,
      );
      ref.onDispose(service.dispose);
      return service;
    });
    // Held as the app holds it, through the connectivity status it watches.
    final service = container.listen(serviceProvider, (_, _) {}).read();
    async.elapse(const Duration(seconds: 10));
    check(server.probes).equals(3);
    check(service.currentStatus).equals(ConnectivityStatus.offline);
    return (service: service, server: server, db: db);
  }

  /// An op queued for [chatId], an update unless [kind] says otherwise, then
  /// [settle]d.
  int queue(
    FakeAsync async,
    AppDatabase db,
    _Settle settle, {
    OutboxKind kind = OutboxKind.updateChat,
    String chatId = 'chat-1',
    Map<String, dynamic> payload = const {},
  }) {
    int? seq;
    unawaited(() async {
      final queued = await db.outboxDao.enqueue(
        kind: kind,
        chatId: chatId,
        payload: payload,
      );
      await settle(db.outboxDao, queued);
      seq = queued;
    }());
    async.elapse(Duration.zero);
    return seq!;
  }

  test('a server under a path is asked how it is under that path', () {
    fakeAsync((async) {
      for (final (url, health) in [
        ('https://server.example', 'https://server.example/health'),
        ('https://server.example/webui', 'https://server.example/webui/health'),
        (
          'https://server.example/webui/',
          'https://server.example/webui/health',
        ),
        // Never another host: the probe carries the server's own headers.
        (
          'https://server.example//webui',
          'https://server.example//webui/health',
        ),
        (
          'https://server.example/webui?a=1#b',
          'https://server.example/webui/health',
        ),
      ]) {
        final gone = serverGone(async, url: url);
        check(gone.server.asked).deepEquals({health});
        gone.service.dispose();
      }
    });
  });

  // A proxy that sends http on to https, as many are set up.
  const home = 'http://server.example/health';
  const secure = 'https://server.example/health';
  for (final (what, answers, asked, status) in [
    (
      'sends its health check on to https is online',
      {home: _sentOnTo(secure), secure: _healthy()},
      [home, secure],
      ConnectivityStatus.online,
    ),
    (
      'sends it on to https, where nothing answers for it, is offline',
      {home: _sentOnTo(secure)},
      [home, secure],
      ConnectivityStatus.offline,
    ),
    (
      'sends it on to another host is offline, and that host is not asked',
      {home: _sentOnTo('https://elsewhere.example/health')},
      [home],
      ConnectivityStatus.offline,
    ),
    (
      'sends it on to a sign-in page is offline',
      {
        home: _sentOnTo('https://server.example/login'),
        'https://server.example/login': (200, null, 'text/html'),
      },
      [home, 'https://server.example/login'],
      ConnectivityStatus.offline,
    ),
  ]) {
    test('a server that $what', () {
      fakeAsync((async) {
        const config = ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'http://server.example',
          customHeaders: {'X-Gate': 'open'},
        );
        final server = _Redirecting(answers);
        final dio = createConnectivityHealthClient(config)
          ..httpClientAdapter = server;
        final network = _Network();
        addTearDown(network.dispose);
        final container = ProviderContainer(
          overrides: [
            activeServerProvider.overrideWith((_) async => config),
            apiServiceProvider.overrideWithValue(null),
            appDatabaseProvider.overrideWithValue(null),
            connectivityServiceProvider.overrideWith((ref) {
              final service = ConnectivityService(
                dio,
                ref,
                network,
                true,
                FakeAppLifecycle(),
              );
              ref.onDispose(service.dispose);
              return service;
            }),
          ],
        );
        unawaited(container.read(activeServerProvider.future));
        async.flushMicrotasks();
        final shown = container.listen(connectivityStatusProvider, (_, _) {});
        for (final time in const [
          Duration(seconds: 10),
          Duration(minutes: 5),
        ]) {
          async.elapse(time);
          check(because: '$time', shown.read()).equals(status);
        }
        check(server.asked.take(asked.length)).deepEquals(asked);
        check(server.asked.toSet()).deepEquals(asked.toSet());
        container.dispose();
        async.flushTimers();
      });
    });
  }

  // The drainer puts an op off as offline once the server is known to be
  // unreachable; one it tried before that failed to reach it. A note's ops
  // queue apart from a folder's, though their ids may match.
  for (final (label, queueWork)
      in <(String, void Function(FakeAsync, AppDatabase))>[
        (
          'an update put off as offline',
          (async, db) => queue(async, db, _putOff),
        ),
        (
          'an update, which has a refused one before it tried again,',
          (async, db) {
            queue(async, db, _park);
            queue(async, db, _putOff);
          },
        ),
        (
          'an update that failed to reach it',
          (async, db) => queue(
            async,
            db,
            (dao, seq) => dao.markFailedRetryable(
              seq,
              error: 'DioException [connection error]',
              nextAttemptAt: 0,
            ),
          ),
        ),
        (
          'an update behind an answer given up on, which lets it past,',
          (async, db) {
            queue(
              async,
              db,
              _park,
              kind: OutboxKind.requestCompletion,
              payload: const {
                'assistantMessageId': 'answer-1',
                'model': 'tide-model',
                'toolIds': <String>[],
              },
            );
            queue(async, db, _putOff);
          },
        ),
        (
          'a note\'s update, beside a parked folder op with the same id,',
          (async, db) {
            queue(
              async,
              db,
              _park,
              kind: OutboxKind.folderUpsert,
              chatId: 'shared-id',
              payload: const {'folderId': 'shared-id', 'createIfAbsent': true},
            );
            queue(
              async,
              db,
              _putOff,
              kind: OutboxKind.noteUpdate,
              chatId: 'shared-id',
              payload: const {'title': 'Tide table'},
            );
          },
        ),
      ]) {
    test('a server that cannot be reached is probed about every 30 s while '
        '$label waits to be sent to it, from the moment it is queued', () {
      fakeAsync((async) {
        final (service: _, :server, :db) = serverGone(async);

        queueWork(async, db);
        async.elapse(const Duration(seconds: 36));
        check(server.probes).equals(4);
        async.elapse(const Duration(seconds: 36));
        check(server.probes).equals(5);
      });
    });
  }

  for (final (label, queueWork)
      in <(String, void Function(FakeAsync, AppDatabase))>[
        ('nothing is queued', (_, _) {}),
        ('only a parked op is queued', (async, db) => queue(async, db, _park)),
        (
          'only an answer held up behind a parked op of its chat is queued',
          (async, db) {
            queue(async, db, _park);
            queue(
              async,
              db,
              _putOff,
              kind: OutboxKind.requestCompletion,
              payload: const {
                'assistantMessageId': 'answer-1',
                'model': 'tide-model',
                'toolIds': <String>[],
              },
            );
          },
        ),
      ]) {
    test('a server that cannot be reached is probed about every 2 minutes '
        'when $label', () {
      fakeAsync((async) {
        final (service: _, :server, :db) = serverGone(async);
        queueWork(async, db);

        async.elapse(const Duration(seconds: 85));
        check(server.probes).equals(3);
        async.elapse(const Duration(seconds: 60));
        check(server.probes).equals(4);
      });
    });
  }

  // #1860: a server that must go through Tailscale, while the node is not
  // ready: every probe is refused before it leaves the device.
  test('a server refused until Tailscale connects is probed about every 2 '
      'minutes, and again the moment Tailscale is ready, after any probe '
      'already under way', () {
    fakeAsync((async) {
      final server = _RefusedServer();
      final dio = Dio()..httpClientAdapter = server;
      final network = _Network();
      addTearDown(network.dispose);
      final ready = NotifierProvider<_Flag, bool>(_Flag.new);
      final container = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith(
            (_) async => const ServerConfig(
              id: 'server',
              name: 'Server',
              url: 'https://server.example',
            ),
          ),
          apiServiceProvider.overrideWithValue(null),
          tailscaleReadyProvider.overrideWith((ref) => ref.watch(ready)),
        ],
      );
      addTearDown(container.dispose);
      unawaited(container.read(activeServerProvider.future));
      async.flushMicrotasks();
      final serviceProvider = Provider<ConnectivityService>((ref) {
        final service = ConnectivityService(
          dio,
          ref,
          network,
          false,
          FakeAppLifecycle(),
        );
        ref.onDispose(service.dispose);
        return service;
      });
      final service = container.listen(serviceProvider, (_, _) {}).read();
      async.elapse(const Duration(seconds: 10));
      check(server.probes).equals(3);
      check(service.currentStatus).equals(ConnectivityStatus.offline);

      // Refused, nothing spins: the next probe is the rhythm's.
      async.elapse(const Duration(seconds: 85));
      check(server.probes).equals(3);
      async.elapse(const Duration(seconds: 60));
      check(server.probes).equals(4);

      // Long before the rhythm's next probe, two minutes away.
      container.read(ready.notifier).value = true;
      async.elapse(const Duration(seconds: 1));
      check(server.probes).equals(5);

      // Not ready again; a probe sets out, and is still out when Tailscale
      // is ready. Its refusal is not the answer: a new probe follows it.
      container.read(ready.notifier).value = false;
      final held = server.hold = Completer<void>();
      unawaited(service.checkNow());
      async.elapse(const Duration(milliseconds: 1));
      check(server.probes).equals(6);
      container.read(ready.notifier).value = true;
      async.elapse(const Duration(milliseconds: 500));
      check(server.probes).equals(6);
      held.complete();
      async.elapse(const Duration(milliseconds: 500));
      check(server.probes).equals(7);
    });
  });

  test('once nothing waits to be sent, the server is probed about every 2 '
      'minutes again', () {
    fakeAsync((async) {
      final (service: _, :server, :db) = serverGone(async);
      final seq = queue(async, db, _putOff);
      async.elapse(const Duration(seconds: 36));
      check(server.probes).equals(4);

      // The update leaves the outbox while the server is still away.
      unawaited(db.outboxDao.markDone(seq));
      async.elapse(const Duration(seconds: 90));
      check(server.probes).equals(4);
      async.elapse(const Duration(seconds: 60));
      check(server.probes).equals(5);
    });
  });

  test('with no server to ask, a check that ends after the network went does '
      'not say it is back', () {
    fakeAsync((async) {
      final network = _Network();
      addTearDown(network.dispose);
      final container = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((_) async => null),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      unawaited(container.read(activeServerProvider.future));
      async.flushMicrotasks();
      final serviceProvider = Provider<ConnectivityService>((ref) {
        final service = ConnectivityService(
          Dio(),
          ref,
          network,
          true,
          FakeAppLifecycle(),
        );
        ref.onDispose(service.dispose);
        return service;
      });
      final service = container.listen(serviceProvider, (_, _) {}).read();
      // The first check is under way.
      network.report(up: false);
      async.flushMicrotasks();
      check(service.currentStatus).equals(ConnectivityStatus.offline);
      async.elapse(const Duration(minutes: 5));
      check(service.currentStatus).equals(ConnectivityStatus.offline);

      network.report(up: true);
      async.flushMicrotasks();
      check(service.currentStatus).equals(ConnectivityStatus.online);
    });
  });

  test('a probe a failed request asked for keeps its time when nothing waits '
      'to be sent any more', () {
    fakeAsync((async) {
      // Unspread: offline at 6 s, after probes at 0, 3 and 6 s.
      final (service: _, :server, :db) = serverGone(async, random: _Steady());
      // Queued at 10 s: the next probe is due at 40 s.
      final seq = queue(async, db, _putOff);
      async.elapse(const Duration(milliseconds: 29500));
      check(server.probes).equals(3);

      // A request fails at 39.5 s and asks for a probe at 40.5 s: the one at
      // 40 s goes, as a probe the failure asked for.
      ConnectivityService.reportTransportFailure(
        Uri.parse('https://server.example'),
      );
      // The update leaves the outbox meanwhile.
      unawaited(db.outboxDao.markDone(seq));
      async.elapse(const Duration(seconds: 1));
      check(server.probes).equals(4);
    });
  });
}

/// A server that must go through Tailscale while the node is not ready:
/// each probe is refused before it is sent.
final class _RefusedServer implements HttpClientAdapter {
  int probes = 0;

  /// Keeps the next probe out until it completes.
  Completer<void>? hold;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    probes += 1;
    final held = hold;
    hold = null;
    await held?.future;
    throw DioException(
      requestOptions: options,
      error: const TailscaleRouteRefused(TailscaleRefusalReason.starting),
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Flag extends Notifier<bool> {
  @override
  bool build() => false;

  set value(bool next) => state = next;
}

/// Spreads nothing: every probe comes at its rhythm's exact time.
final class _Steady implements Random {
  @override
  int nextInt(int max) => max ~/ 2;

  @override
  double nextDouble() => 0.5;

  @override
  bool nextBool() => false;
}

Future<void> _putOff(OutboxDao dao, int seq) =>
    dao.markOfflineDeferred(seq, nextAttemptAt: 0);

Future<void> _park(OutboxDao dao, int seq) =>
    dao.markParked(seq, error: 'not the owner');

/// What the drainer made of a queued op.
typedef _Settle = Future<void> Function(OutboxDao dao, int seq);

/// The account's server, gone: each health probe is answered 503.
final class _Server implements HttpClientAdapter {
  int probes = 0;
  final asked = <String>{};

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    probes += 1;
    asked.add('${options.uri}');
    return ResponseBody.fromString('', 503);
  }

  @override
  void close({bool force = false}) {}
}

typedef _Answer = (int status, String? location, String type);

_Answer _sentOnTo(String location) => (301, location, 'text/html');
_Answer _healthy() => (200, null, Headers.jsonContentType);

/// Answers each address as told, and any other with 503.
final class _Redirecting implements HttpClientAdapter {
  _Redirecting(this.answers);

  final Map<String, _Answer> answers;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.uri}');
    check(options.headers['X-Gate']).equals('open');
    final (status, location, type) =
        answers['${options.uri}'] ?? (503, null, 'text/html');
    return ResponseBody.fromString(
      '{}',
      status,
      headers: {
        Headers.contentTypeHeader: [type],
        'location': [?location],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A network that is up until it is [report]ed gone.
final class _Network implements ConnectivityPort {
  final StreamController<bool> _changes = StreamController<bool>.broadcast();

  void report({required bool up}) => _changes.add(up);

  @override
  Future<bool> hasNetworkInterface() async => true;

  @override
  Stream<bool> get onChanged => _changes.stream;

  Future<void> dispose() => _changes.close();
}
