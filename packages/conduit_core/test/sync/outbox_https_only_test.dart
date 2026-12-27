import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageErrorFor;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/server_config.dart';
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
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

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

  static Future<_Outbox> withMessage() async {
    final db = AppDatabase(NativeDatabase.memory());
    final remapper = IdRemapper(db);
    addTearDown(() async {
      await remapper.dispose();
      await db.close();
    });
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'c1',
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
            id: 'q1',
            chatId: 'c1',
            role: 'user',
            content: 'When is low tide?',
            payload: '{"childrenIds":[]}',
            createdAt: 1,
            orderIndex: 0,
            dirty: const Value(true),
          ),
        );
    await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'c1',
      payload: {'assistantMessageId': 'a1', 'model': 'm', 'toolIds': []},
    );
    return _Outbox._(db, remapper);
  }

  final AppDatabase _db;
  final IdRemapper _remapper;
  final _clock = _Clock();
  final answers = _Answers();

  /// The engine makes one for each client, and so for each address.
  OutboxDrainer drainer(
    ApiService api, {
    Future<bool> Function({bool refused})? serverAnswers,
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

  /// What the answer shows while it waits.
  Future<QueuedCompletionDisplay?> shown() async => queuedCompletionDisplaysOf(
    await _db.select(_db.outboxOps).get(),
    isOnline: true,
  )['a1'];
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

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final who = options.uri.path == '/api/v1/auths/';
    if (who) asked.add('${options.uri}');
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
        'id': 'c1',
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
