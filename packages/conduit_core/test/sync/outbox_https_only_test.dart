import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageErrorFor;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// A message sent to a server saved with http that sends it on to https,
/// through the outbox and the client the app has.
void main() {
  late WorkerManager workers;
  setUp(() => workers = WorkerManager(maxConcurrentTasks: 1));
  tearDown(() => workers.dispose());

  ApiService api(String url, _Server server, {bool cookie = false}) =>
      ApiService(
        serverConfig: ServerConfig(
          id: 's',
          name: 'Reef',
          url: url,
          customHeaders: {if (cookie) 'Cookie': 'proxy_session=kept'},
        ),
        workerManager: workers,
        authToken: 'token',
      )..dio.httpClientAdapter = server;

  // A server behind a sign-in proxy is asked who is signed in before what it
  // refused counts. That is a read, which follows the redirect.
  for (final proxyAsks in [false, true]) {
    for (final code in [301, 308]) {
      test('$code, with a proxy that '
          '${proxyAsks ? 'asks for its sign-in: that comes first' : 'lets the '
                    'app through: the message says why it waits'}', () async {
        final server = _Server(code, null)..proxyAsks = proxyAsks;
        final client = api('http://chat.example', server, cookie: true);
        final container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(client),
            proxySignInShownInPlaceProvider.overrideWith((ref) => true),
          ],
        );
        addTearDown(container.dispose);
        final outbox = await _Outbox.withMessage();
        await outbox
            .drainer(
              client,
              serverAnswers: container
                  .read(proxySignInNeededProvider.notifier)
                  .serverAnswers,
            )
            .drain();

        check(server.asked).deepEquals([
          'http://chat.example/api/v1/auths/',
          'https://chat.example/api/v1/auths/',
        ]);
        check((await outbox.shown())?.httpsOnly).equals(!proxyAsks);
        check(container.read(proxySignInNeededProvider))
            .equals(proxyAsks ? 's' : null);
      });
    }
  }

  // The question who is signed in may not follow to another port, so no proxy's
  // sign-in is found there.
  test('to https on another port, with a proxy\'s session: the message says '
      'why it waits, and nothing goes to that port', () async {
    final server = _Server(
      308,
      (from) => ['${from.replace(scheme: 'https', port: 8443)}'],
    );
    final client = api('http://chat.example', server, cookie: true);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(client),
        proxySignInShownInPlaceProvider.overrideWith((ref) => true),
      ],
    );
    addTearDown(container.dispose);
    final outbox = await _Outbox.withMessage();
    await outbox
        .drainer(
          client,
          serverAnswers: container
              .read(proxySignInNeededProvider.notifier)
              .serverAnswers,
        )
        .drain();

    check((await outbox.shown())?.httpsOnly).equals(true);
    check(server.asked).deepEquals(['http://chat.example/api/v1/auths/']);
    check(server.saves).equals(0);
    check(container.read(proxySignInNeededProvider)).isNull();

    // It says nothing of who refused another request.
    check(
      await container.read(proxySignInNeededProvider.notifier).serverAnswers(),
    ).isFalse();
  });

  // Who is signed in is sent on, so that the refusal of what was sent may be a
  // proxy's: it is not the server's own. Only the https address helps.
  test('refused at http, by a server that leads to https on another port: the '
      'message is not given up, and says that it waits for https', () async {
    final server = _Server(
      308,
      (from) => ['${from.replace(scheme: 'https', port: 8443)}'],
    )..answersAtHttp = (path) => path.startsWith('/api/v1/chats/');
    final client = api('http://chat.example', server, cookie: true);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(client),
        proxySignInShownInPlaceProvider.overrideWith((ref) => true),
      ],
    );
    addTearDown(container.dispose);
    final needed = container.read(proxySignInNeededProvider.notifier);
    final outbox = await _Outbox.withMessage();
    await outbox
        .drainer(
          client,
          serverAnswers: needed.serverAnswers,
          needsHttps: needed.needsHttps,
        )
        .drain();

    check(await outbox.waiting()).isTrue();
    check((await outbox.shown())?.httpsOnly).equals(true);
    check(server.requests.map((request) => request.uri.scheme).toSet())
        .deepEquals({'http'});
    check(container.read(proxySignInNeededProvider)).isNull();
  });

  // Open WebUI 0.14's access token lasts 15 minutes, and what renews it is held
  // back from an address that only leads to https.
  for (final to in ['https://chat.example', 'https://chat.example:8443']) {
    test(
      'a session that has run out: the message says that it waits for https, '
      'nobody is signed out, and it is renewed at $to',
      () async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        final device = await SignOutDevice.open();
        addTearDown(() async {
          await device.close();
          PreferencesStore.debugReset();
          OpenWebUiServerVersions.debugReset();
        });
        final openWebUi = FakeOpenWebUiSessions()
          ..users['ada@example.test'] = (
            id: 'user-a',
            password: 'invented-word',
          );
        final front = _SendsOn(openWebUi, Uri.parse(to).port);
        await device.storage.saveServerConfigs([
          const ServerConfig(id: 'a', name: 'Reef', url: 'http://chat.example'),
        ]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: front);
        check(
          await process.auth.login(
            'ada@example.test',
            'invented-word',
            rememberCredentials: true,
          ),
        ).isTrue();
        front.toHttps = true;
        openWebUi.expireAccessTokens();

        final container = process.container;
        final needed = container.read(proxySignInNeededProvider.notifier);
        final outbox = await _Outbox.withMessage();
        await outbox
            .drainer(
              container.read(apiServiceProvider)!,
              serverAnswers: needed.serverAnswers,
              needsHttps: needed.needsHttps,
            )
            .drain();

        check(front.sentOverHttp).isEmpty();
        final shown = await outbox.shown();
        check(shown).isNotNull();
        check(shown!.httpsOnly).isTrue();
        check(shown.isOffline).isFalse();
        final token = process.current.token;
        check(token).isNotNull();
        check(await device.storage.getSavedCredentialsStrict()).isNotNull();

        final registry = await device.storage.getOpenWebUiRegistryStrict();
        await device.storage.editServerEndpoints(
          registry.servers.single.id,
          (endpoints) => [OpenWebUiEndpoint(id: endpoints.single.id, url: to)],
        );
        container.invalidate(serverConfigsProvider);
        await container.read(activeServerProvider.future);
        final user = await container.read(apiServiceProvider)!.getCurrentUser();
        check(user.id).equals('user-a');
        check(process.current.token).isNotNull().not((it) => it.equals(token!));
      },
    );
  }

  for (final (port, https) in [(80, 443), (8080, 8443)]) {
    test('from port $port only an address that leads to the same one at https '
        'is said to lead there', () async {
      for (final (what, leads, at) in <(String, bool, Uri Function(Uri))>[
        ('the same', true, (from) => from),
        ('a sign-in page', false, (from) => from.replace(path: '/sign-in')),
        ('that comes back', false, (from) => from.replace(query: 'next=1')),
      ]) {
        final server = _Server(
          308,
          (from) => ['${at(from).replace(scheme: 'https', port: https)}'],
        );
        final client = api('http://chat.example:$port', server);
        check(because: what, await client.leadsToHttps()).equals(leads);
      }
    });
  }

  test('a server that sends on only its health check does not lead to '
      'https', () async {
    final server = _Server(308, null)
      ..answersAtHttp = (path) => path != '/health';
    final client = api('http://chat.example', server);
    check(await client.leadsToHttps()).isFalse();
  });

  test('the question never leaves http, where no certificate is shown, and '
      'has nothing of the user', () async {
    for (final to in [
      null,
      (Uri _) => ['https://chat.example/sign-in'],
    ]) {
      final server = _Server(301, to);
      final client = api('http://chat.example', server, cookie: true);
      await client.leadsToHttps();
      check(server.requests).isNotEmpty();
      for (final request in server.requests) {
        check(request.uri.scheme).equals('http');
        final names = request.headers.keys.map((name) => name.toLowerCase());
        check(names).not((it) => it.contains('authorization'));
        check(names).not((it) => it.contains('cookie'));
      }
    }
  });

  test('the question itself ends after five seconds', () {
    fakeAsync((time) {
      final server = _Server(301, null)..neverAnswers = true;
      bool? leads;
      unawaited(
        api(
          'http://chat.example',
          server,
        ).leadsToHttps().then<void>((answer) => leads = answer),
      );
      time.elapse(const Duration(milliseconds: 4900));
      check(leads).isNull();
      check(server.ended).equals(0);
      time.elapse(const Duration(milliseconds: 200));
      check(leads).equals(false);
      check(server.ended).equals(1);
    });
  });

  test('a proxy that asks for its sign-in while the question is out comes '
      'first', () async {
    final server = _Server(301, null)..proxyAsks = true;
    final client = api('http://chat.example', server, cookie: true);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(client),
        proxySignInShownInPlaceProvider.overrideWith((ref) => true),
      ],
    );
    addTearDown(container.dispose);
    final needed = container.read(proxySignInNeededProvider.notifier);
    server.onQuestion = () async {
      needed.ask();
      while (container.read(proxySignInNeededProvider) == null) {
        await pumpEventQueue();
      }
    };
    check(await needed.needsHttps()).isFalse();
    check(container.read(proxySignInNeededProvider)).equals('s');
  });

  test('a drainer whose server is no longer in use asks nothing, and writes '
      'nothing over what the next one decided', () async {
    final outbox = await _Outbox.withMessage();
    final server = _Server(301, null);
    var current = true;
    var asked = 0;
    final answer = Completer<bool>();
    final old = outbox.drainer(
      api('http://chat.example', server),
      serverAnswers: ({refused = true, sentOn = false}) async => false,
      needsHttps: () {
        asked++;
        return answer.future;
      },
      isCurrent: () => current,
    );
    final draining = old.drain();
    while (asked == 0) {
      await pumpEventQueue();
    }

    // The address changes, and the next one finds no server there.
    current = false;
    await outbox
        .drainer(
          api('http://chat.example', server),
          serverAnswers: ({refused = true, sentOn = false}) async => false,
        )
        .drain();
    final decided = await outbox.ops();
    check(decided.map((op) => op.$3)).contains('offline');
    answer.complete(true);
    await draining;
    check(await outbox.ops()).deepEquals(decided);

    final late = await _Outbox.withMessage();
    await late
        .drainer(
          api('http://chat.example', server),
          serverAnswers: ({refused = true, sentOn = false}) async => false,
          needsHttps: () async {
            asked++;
            return true;
          },
          isCurrent: () => false,
        )
        .drain();
    check(asked).equals(1);
  });

  test('what waits in several chats asks once in a drain whether the address '
      'leads to https', () async {
    final outbox = await _Outbox.withMessage(chats: ['c1', 'c2', 'c3']);
    var asked = 0;
    final server = _Server(301, null);
    final drainer = outbox.drainer(
      api('http://chat.example', server),
      serverAnswers: ({refused = true, sentOn = false}) async => false,
      needsHttps: () async {
        asked++;
        return false;
      },
    );
    await drainer.drain();
    check(server.sentOverHttp).equals(3);
    check(asked).equals(1);

    await drainer.resetBackoff();
    await drainer.drain();
    check(server.sentOverHttp).equals(6);
    check(asked).equals(2);
  });

  for (final underWay in [false, true]) {
    test('a connection that returns ${underWay ? 'during' : 'after'} the try '
        'sends nothing more over http', () async {
      final outbox = await _Outbox.withMessage();
      final server = _Server(308, null);
      final drainer = outbox.drainer(api('http://chat.example', server));
      if (underWay) server.onHttp = drainer.resetBackoff;
      await drainer.drain();
      if (!underWay) await drainer.onConnectivityRegained();
      await drainer.drain();

      check(server.sentOverHttp).equals(1);
      check(await outbox.waiting()).isTrue();
    });
  }

  List<String> same(Uri from) => ['${from.replace(scheme: 'https')}'];
  for (final (code, what, to, httpsOnly)
      in <(int, String, List<String> Function(Uri), bool)>[
        (301, 'its https', same, true),
        (302, 'its https', same, true),
        (307, 'its https', same, true),
        (308, 'its https', same, true),
        (
          308,
          'https on another port',
          (from) => ['${from.replace(scheme: 'https', port: 8443)}'],
          true,
        ),
        (
          308,
          'a sign-in page on another port',
          (_) => ['https://chat.example:8443/login'],
          false,
        ),
        (302, 'a sign-in page', (_) => ['https://chat.example/login'], false),
        (
          302,
          'a sign-in page that comes back',
          (from) => ['${from.replace(scheme: 'https', query: 'next=1')}'],
          false,
        ),
        (
          301,
          'another host',
          (from) => ['${from.replace(scheme: 'https', host: 'login.example')}'],
          false,
        ),
        (301, 'http', (_) => ['http://chat.example/api/'], false),
        (
          308,
          'two places',
          (from) => [...same(from), 'https://b.example'],
          false,
        ),
      ]) {
    test('$code to $what: the message waits and '
        '${httpsOnly ? 'says at once why, and goes out at the https '
                  'address' : 'shows nothing for one failed try'}', () async {
      final outbox = await _Outbox.withMessage();
      final server = _Server(code, to);
      await outbox.drainer(api('http://chat.example', server)).drain();

      check(server.saves).equals(0);
      check((await outbox.shown())?.httpsOnly).equals(httpsOnly ? true : null);
      check((await outbox.shown())?.isFailed).equals(httpsOnly ? false : null);

      // No time passes: the wait for the next try is not over.
      await outbox.drainer(api('https://chat.example', server)).drain();

      check(server.saves).equals(httpsOnly ? 1 : 0);
      check(outbox.answers.asked).deepEquals([if (httpsOnly) 'c1']);
      // Whatever it is, the next try is to come.
      check(await outbox.waiting()).equals(!httpsOnly);
    });

    test('$code to $what: a temporary chat says '
        '${httpsOnly ? 'the same' : 'that it was refused'}', () async {
      final error = await api('http://chat.example', _Server(code, to))
          .sendMessageSession(
            messages: [
              {'role': 'user', 'content': 'When is low tide?'},
            ],
            model: 'm',
            conversationId: 'local:t1',
            responseMessageId: 'a1',
            sessionIdOverride: 'socket',
          )
          .then<Object?>((_) => null, onError: (Object error) => error);

      check(
        chatMessageErrorFor(error!).failure?.known,
      ).equals(httpsOnly ? AnswerErrorCode.httpsOnly : AnswerErrorCode.refused);
    });
  }
}

/// The app's outbox, with a message in a saved chat waiting to go.
final class _Outbox {
  _Outbox._(this._db, this._remapper);

  static Future<_Outbox> withMessage({
    List<String> chats = const ['c1'],
  }) async {
    final db = AppDatabase(NativeDatabase.memory());
    final remapper = IdRemapper(db);
    addTearDown(() async {
      await remapper.dispose();
      await db.close();
    });
    for (final chat in chats) {
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: chat,
              title: 'Tide',
              createdAt: 1,
              updatedAt: 2,
              dirty: const Value(true),
              bodySynced: const Value(true),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'q-$chat',
              chatId: chat,
              role: 'user',
              content: 'When is low tide?',
              payload: '{"childrenIds":[]}',
              createdAt: 1,
              orderIndex: 0,
              dirty: const Value(true),
            ),
          );
      await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chat);
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chat,
        payload: {
          'assistantMessageId': chat == 'c1' ? 'a1' : 'a-$chat',
          'model': 'm',
          'toolIds': [],
        },
      );
    }
    return _Outbox._(db, remapper);
  }

  final AppDatabase _db;
  final IdRemapper _remapper;
  final _clock = _Clock();
  final answers = _Answers();

  /// The engine makes one for each client, and so for each address.
  OutboxDrainer drainer(
    ApiService api, {
    Future<bool> Function({bool refused, bool sentOn})? serverAnswers,
    Future<bool> Function()? needsHttps,
    bool Function()? isCurrent,
  }) {
    final client = ApiSyncApiClient(api, ownsDatabase: (_) => true);
    final locks = ConversationLocks();
    return OutboxDrainer(
      db: _db,
      clock: _clock,
      backoff: Backoff(jitter: () => 0.5),
      isOnline: () => true,
      completion: answers,
      serverAnswers: serverAnswers,
      needsHttps: needsHttps,
      isCurrent: isCurrent,
      adapters: [
        ChatAdapter(
          pull: PullSync(
            client: client,
            db: _db,
            locks: locks,
            remapper: _remapper,
          ),
          push: PushSync(
            client: client,
            db: _db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: _clock,
            remapper: _remapper,
          ),
        ),
      ],
    );
  }

  /// Whether everything here waits for a next try.
  Future<bool> waiting() async => (await _db.select(_db.outboxOps).get()).any(
    (op) => op.status == OutboxStatus.pending,
  );

  /// Each op as it is stored: its state, why it waits, and until when.
  Future<List<(int, String, String?, int?)>> ops() async => [
    for (final op in await _db.select(_db.outboxOps).get())
      (op.seq, op.status, op.lastError, op.nextAttemptAt),
  ];

  /// What the answer shows while it waits.
  Future<QueuedCompletionDisplay?> shown() async => queuedCompletionDisplaysOf(
    await _db.select(_db.outboxOps).get(),
    isOnline: true,
  )['a1'];
}

/// What stands in front of [server]: once [toHttps], it sends everything asked
/// over http on there.
final class _SendsOn implements HttpClientAdapter {
  _SendsOn(this.server, this.port);

  final HttpClientAdapter server;

  /// Of the https address.
  final int port;
  bool toHttps = false;

  /// The paths of what was sent, not read, over http since.
  final sentOverHttp = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!toHttps || !options.uri.isScheme('http')) {
      return server.fetch(options, requestStream, cancelFuture);
    }
    if (options.method != 'GET') sentOverHttp.add(options.uri.path);
    return ResponseBody.fromString(
      '',
      301,
      headers: {
        'location': ['${options.uri.replace(scheme: 'https', port: port)}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Server implements HttpClientAdapter {
  _Server(this.code, this.to);

  final int code;

  /// Where http leads; null for the same at https.
  final List<String> Function(Uri from)? to;

  /// Whether a proxy answers who is signed in with its own page.
  bool proxyAsks = false;

  /// Each time it was asked who is signed in.
  final asked = <String>[];

  /// The saves asked for over http; [onHttp] runs during the first.
  int sentOverHttp = 0;
  Future<void> Function()? onHttp;

  /// The saves that arrived.
  int saves = 0;

  /// What of http is answered in place, by its path.
  bool Function(String path)? answersAtHttp;

  /// Every request; [onQuestion] runs during the first.
  final requests = <RequestOptions>[];
  Future<void> Function()? onQuestion;

  /// While set, nothing is answered; how many requests were given up.
  bool neverAnswers = false;
  int ended = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final who = options.uri.path == '/api/v1/auths/';
    if (who) asked.add('${options.uri}');
    requests.add(options);
    if (neverAnswers) {
      unawaited(cancelFuture?.then((_) => ended++));
      return Completer<ResponseBody>().future;
    }
    if (requests.length == 1) await onQuestion?.call();
    if (options.uri.isScheme('http') &&
        (answersAtHttp?.call(options.uri.path) ?? false)) {
      return ResponseBody.fromString('{}', 401);
    }
    if (options.uri.isScheme('http')) {
      if (options.method == 'POST' && sentOverHttp++ == 0) await onHttp?.call();
      return ResponseBody.fromString(
        '<html><h1>Moved</h1></html>',
        code,
        headers: {
          'location':
              to?.call(options.uri) ??
              ['${options.uri.replace(scheme: 'https')}'],
          Headers.contentTypeHeader: ['text/html'],
        },
      );
    }
    if (who && proxyAsks) {
      return ResponseBody.fromString(
        '<html><h1>Sign in</h1></html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
    }
    if (options.method == 'POST') saves++;
    return ResponseBody.fromString(
      jsonEncode({
        'id': options.uri.pathSegments.last,
        'user_id': 'me',
        'title': 'Tide',
        'chat': <String, dynamic>{},
        'created_at': 1,
        'updated_at': 3,
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

final class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => asked.add(chatId);
}
