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
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/connectivity_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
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

  /// How long it took from each look at [server] to the next, in seconds, over
  /// the next [seconds].
  List<int> waits(FakeAsync async, int Function() probes, int seconds) {
    final waits = <int>[];
    var since = 0, seen = probes();
    for (var second = 0; second < seconds; second++) {
      async.elapse(const Duration(seconds: 1));
      since++;
      if (probes() == seen) continue;
      seen = probes();
      waits.add(since);
      since = 0;
    }
    return waits;
  }

  /// The rhythm of a server long gone: the waits between its looks.
  void checkRhythm(
    FakeAsync async,
    int Function() probes, {
    required int from,
    required int to,
  }) {
    async.elapse(const Duration(minutes: 3));
    final between = waits(async, probes, 600).skip(1);
    check(between.reduce(min)).isGreaterOrEqual(from);
    check(between.reduce(max)).isLessOrEqual(to);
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

        // Asked at once whether it is back, then at that rhythm.
        queueWork(async, db);
        async.elapse(const Duration(seconds: 2));
        check(server.probes).equals(4);
        checkRhythm(async, () => server.probes, from: 24, to: 37);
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
    test('a server that cannot be reached is probed up to once a minute '
        'when $label', () {
      fakeAsync((async) {
        final (service: _, :server, :db) = serverGone(async);
        queueWork(async, db);
        checkRhythm(async, () => server.probes, from: 40, to: 61);
      });
    });
  }

  // #1860: a server that must go through Tailscale, while the node is not
  // ready: every probe is refused before it leaves the device.
  test('a server refused until Tailscale connects is probed up to once '
      'a minute, and again the moment Tailscale is ready, after any probe '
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
      checkRhythm(async, () => server.probes, from: 40, to: 61);

      // Long before the rhythm's next probe, most of a minute away.
      var before = server.probes;
      for (var second = 0; second < 61 && server.probes == before; second++) {
        async.elapse(const Duration(seconds: 1));
      }
      check(server.probes).equals(before + 1);
      before = server.probes;
      container.read(ready.notifier).value = true;
      async.elapse(const Duration(seconds: 1));
      check(server.probes).equals(before + 1);

      // Not ready again; a probe sets out, and is still out when Tailscale
      // is ready. Its refusal is not the answer: a new probe follows it.
      container.read(ready.notifier).value = false;
      final held = server.hold = Completer<void>();
      unawaited(service.checkNow());
      async.elapse(const Duration(milliseconds: 1));
      check(server.probes).equals(before + 2);
      container.read(ready.notifier).value = true;
      async.elapse(const Duration(milliseconds: 500));
      check(server.probes).equals(before + 2);
      held.complete();
      async.elapse(const Duration(milliseconds: 500));
      check(server.probes).equals(before + 3);
    });
  });

  test('once nothing waits to be sent, the server is probed up to once a '
      'minute again', () {
    fakeAsync((async) {
      final (service: _, :server, :db) = serverGone(async);
      final seq = queue(async, db, _putOff);
      checkRhythm(async, () => server.probes, from: 24, to: 37);

      // The update leaves the outbox while the server is still away.
      unawaited(db.outboxDao.markDone(seq));
      checkRhythm(async, () => server.probes, from: 40, to: 61);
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
      // Queued at 10 s and looked for at 11 and 27 s: the next probe is due at
      // 57 s.
      final seq = queue(async, db, _putOff);
      async.elapse(const Duration(milliseconds: 46500));
      check(server.probes).equals(5);

      // A request fails at 56.5 s and asks for a probe at 57.5 s: the one at
      // 57 s goes, as a probe the failure asked for.
      ConnectivityService.reportTransportFailure(
        Uri.parse('https://server.example'),
      );
      // The update leaves the outbox meanwhile.
      unawaited(db.outboxDao.markDone(seq));
      async.elapse(const Duration(seconds: 1));
      check(server.probes).equals(6);
    });
  });

  group('the live connection', () {
    const address = 'https://server.example';

    /// The account's server up and its socket connected, nothing asked for a
    /// while, and the next check of the rhythm's own two minutes away.
    ({
      ConnectivityService service,
      _Server server,
      SocketService live,
      io.Socket socket,
      FakeAppLifecycle lifecycle,
      AppDatabase db,
    })
    quiet(FakeAsync async, {String liveAt = address, Random? random}) {
      ConnectivityService.debugResetTrafficSignals();
      final (:service, :server, :db) = serverGone(
        async,
        random: random ?? _Steady(),
      );
      server.up = true;
      unawaited(service.checkNow());
      async.elapse(Duration.zero);
      check(service.currentStatus).equals(ConnectivityStatus.online);
      server.probes = 0;
      late io.Socket socket;
      final lifecycle = FakeAppLifecycle();
      final live = SocketService(
        serverConfig: ServerConfig(id: 'server', name: 'Server', url: liveAt),
        lifecycle: lifecycle,
        socketFactory: (base, _, _) => socket = io.io(base, <String, dynamic>{
          'autoConnect': false,
          'forceNew': true,
          'reconnection': false,
        }),
      );
      addTearDown(live.dispose);
      unawaited(live.connect());
      socket
        ..connected = true
        ..emitReserved('connect');
      return (
        service: service,
        server: server,
        live: live,
        socket: socket,
        lifecycle: lifecycle,
        db: db,
      );
    }

    void ends(io.Socket socket, String reason) => socket
      ..connected = false
      ..emitReserved('disconnect', reason);

    for (final reason in ['transport close', 'ping timeout']) {
      test('ending by itself ($reason) has the server looked at, and gone '
          'after the third look', () {
        fakeAsync((async) {
          final (:service, :server, live: _, :socket, lifecycle: _, db: _) =
              quiet(async);
          server.up = false;
          ends(socket, reason);
          async.elapse(const Duration(milliseconds: 6900));
          check(server.probes).equals(2);
          check(service.currentStatus).equals(ConnectivityStatus.online);
          check(service.serverFailedItsChecks).isFalse();
          async.elapse(const Duration(milliseconds: 200));
          check(server.probes).equals(3);
          check(service.currentStatus).equals(ConnectivityStatus.offline);
          check(service.serverFailedItsChecks).isTrue();

          // Anything it answers brings it back at once.
          ConnectivityService.noteSuccessfulTraffic(Uri.parse(address));
          async.flushMicrotasks();
          check(service.currentStatus).equals(ConnectivityStatus.online);
          check(service.serverFailedItsChecks).isFalse();
        });
      });
    }

    // The connection tried again at least once a minute by itself, which it does
    // not while the server counts as gone.
    test('ending has the server looked at no less than once a minute until it '
        'is back', () {
      fakeAsync((async) {
        final (service: _, :server, live: _, :socket, lifecycle: _, db: _) =
            quiet(async, random: _Longest());
        server.up = false;
        ends(socket, 'transport close');
        final gone = waits(async, () => server.probes, 600);
        check(gone.reduce(max)).isLessOrEqual(60);
        // And soon at first: most outages are a restart.
        check(gone.take(6).reduce((a, b) => a + b)).isLessOrEqual(80);
        check(gone.length).isLessOrEqual(16);
      });
    });

    test('ending as the server starts again keeps nothing waiting that is sent '
        'once it is back', () {
      fakeAsync((async) {
        final (:service, :server, live: _, :socket, lifecycle: _, :db) = quiet(
          async,
        );
        server.up = false;
        ends(socket, 'transport close');
        // Looked at after 63 s the last time, and next after 113.
        async.elapse(const Duration(seconds: 65));
        check(service.currentStatus).equals(ConnectivityStatus.offline);
        server.up = true;
        async.elapse(const Duration(seconds: 5));
        check(service.currentStatus).equals(ConnectivityStatus.offline);
        queue(async, db, (_, _) async {});
        async.elapse(const Duration(seconds: 1));
        check(service.currentStatus).equals(ConnectivityStatus.online);
      });
    });

    test('ending in a hiccup shorter than the looks is no news', () {
      fakeAsync((async) {
        final (:service, :server, live: _, :socket, lifecycle: _, db: _) =
            quiet(async);
        final news = <ConnectivityStatus>[];
        final listening = service.statusStream.listen(news.add);
        server.up = false;
        ends(socket, 'transport close');
        async.elapse(const Duration(seconds: 5));
        server.up = true;
        async.elapse(const Duration(seconds: 10));
        check(server.probes).equals(3);
        check(news).isEmpty();
        // And then back to the rhythm of a server that answers.
        async.elapse(const Duration(seconds: 100));
        check(server.probes).equals(3);
        unawaited(listening.cancel());
      });
    });

    test('ended by the app, or another server\'s, has nothing looked at', () {
      final ended =
          <
            String,
            void Function(io.Socket, SocketService, FakeAppLifecycle, FakeAsync)
          >{
            'the app\'s own end': (socket, _, _, _) =>
                ends(socket, 'io client disconnect'),
            'the account left': (socket, live, _, _) {
              live.dispose();
              ends(socket, 'transport close');
            },
            'the app put away': (socket, _, lifecycle, async) {
              lifecycle.emit(AppLifecyclePhase.paused);
              async.flushMicrotasks();
              ends(socket, 'transport close');
            },
            'a new one in its place': (socket, live, _, _) {
              unawaited(live.connect(force: true));
              ends(socket, 'transport close');
            },
          };
      for (final MapEntry(key: how, value: act) in ended.entries) {
        fakeAsync((async) {
          final (service: _, :server, :live, :socket, :lifecycle, db: _) =
              quiet(async);
          act(socket, live, lifecycle, async);
          async.elapse(const Duration(seconds: 60));
          check(because: how, server.probes).equals(0);
        });
      }
      fakeAsync((async) {
        final (service: _, :server, live: _, :socket, lifecycle: _, db: _) =
            quiet(async, liveAt: 'https://elsewhere.example');
        ends(socket, 'transport close');
        async.elapse(const Duration(seconds: 60));
        check(because: 'another server\'s', server.probes).equals(0);
      });
    });
  });

  test('without a network nothing says the server failed its checks', () {
    fakeAsync((async) {
      final network = _Network();
      addTearDown(network.dispose);
      final container = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((_) async => null),
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final serviceProvider = Provider<ConnectivityService>((ref) {
        final service = ConnectivityService(Dio(), ref, network);
        ref.onDispose(service.dispose);
        return service;
      });
      final service = container.listen(serviceProvider, (_, _) {}).read();
      async.flushMicrotasks();
      network.report(up: false);
      async.flushMicrotasks();
      check(service.currentStatus).equals(ConnectivityStatus.offline);
      check(service.serverFailedItsChecks).isFalse();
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

/// Every wait as long as it gets.
final class _Longest implements Random {
  @override
  int nextInt(int max) => max - 1;

  @override
  double nextDouble() => 1;

  @override
  bool nextBool() => true;
}

Future<void> _putOff(OutboxDao dao, int seq) =>
    dao.markOfflineDeferred(seq, nextAttemptAt: 0);

Future<void> _park(OutboxDao dao, int seq) =>
    dao.markParked(seq, error: 'not the owner');

/// What the drainer made of a queued op.
typedef _Settle = Future<void> Function(OutboxDao dao, int seq);

/// The account's server, gone unless [up]: each health probe is answered 503.
final class _Server implements HttpClientAdapter {
  int probes = 0;

  /// It answers after all.
  bool up = false;
  final asked = <String>{};

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    probes += 1;
    asked.add('${options.uri}');
    return ResponseBody.fromString('', up ? 200 : 503);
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
