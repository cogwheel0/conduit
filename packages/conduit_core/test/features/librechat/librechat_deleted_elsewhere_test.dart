import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  final now = DateTime.now().toUtc();

  /// An account's sync over a server of its own.
  Future<(FakeLibreChatServer, AppDatabase, LibreChatSyncEngine)> start({
    bool Function(String id)? isGenerating,
  }) async {
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final fake = FakeLibreChatServer(clock: () => now)..addUser();
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final auth = LibreChatAuthService(server, adapter: fake);
    addTearDown(auth.close);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    final client = LibreChatHttpClient(
      server: server,
      adapter: fake,
      session: LibreChatSessionHandle(
        session: signedIn.session,
        store: InMemoryLibreChatSessionStore(),
        renew: auth.renew,
      ),
    );
    addTearDown(client.close);
    final engine = LibreChatSyncEngine(
      db: db,
      api: LibreChatApiService(client),
      isGenerating: isGenerating,
    );
    addTearDown(engine.close);
    return (fake, db, engine);
  }

  test('a copy read before a conversation deleted elsewhere was found gone '
      'does not bring it back', () async {
    final (fake, db, engine) = await start();
    fake
      ..addConversation('keep', updatedAt: now)
      ..addConversation('gone', updatedAt: now);
    await engine.pull();
    final adapter = LibreChatChatAdapter(engine);
    final before = (await adapter.fetchRaw('gone'))!;
    final conversation = fake.conversations.remove('gone')!;

    await engine.pull(forceReconcile: true);
    check(await db.chatsDao.getChat('gone')).isNull();
    await adapter.mergeServer(before);
    check(await db.chatsDao.getChat('gone')).isNull();

    // Restored on the server, it is listed again.
    fake.conversations['gone'] = conversation;
    await engine.pull(forceReconcile: true);
    check(await db.chatsDao.getChat('gone')).isNotNull();
  });

  // A proxy in front of the server says "not found" for a moment: with a page, or
  // with nothing, as LibreChat itself.
  for (final (name, passedOver, times, page) in [
    ('listed', false, 1, true),
    ('passed over earlier', true, 1, false),
    ('passed over earlier', true, 2, false),
    ('passed over earlier', true, 2, true),
  ]) {
    final stays = times == 1 || page;
    test(
      'a conversation $name that is not found '
      '${times == 1 ? 'once' : 'twice'}${page ? ', by a page,' : ''} '
      '${stays ? 'is asked for again' : 'is given up'}',
      () async {
        final generating = <String>{if (passedOver) 'c1'};
        final (fake, db, engine) = await start(
          isGenerating: generating.contains,
        );
        fake
          ..addConversation(
            'c1',
            updatedAt: now.subtract(const Duration(hours: 1)),
          )
          ..addConversation('c2', updatedAt: now);
        if (passedOver) await engine.pull();
        generating.clear();

        final read = passedOver ? '/api/convos/c1' : '/api/messages/c1';
        int asked() =>
            fake.requests.where((request) => request.uri.path == read).length;
        fake.beforeAnswer = (request) async {
          if (request.uri.path == read && asked() <= times) {
            throw DioException.badResponse(
              statusCode: 404,
              requestOptions: RequestOptions(path: read),
              response: Response(
                requestOptions: RequestOptions(path: read),
                statusCode: 404,
                data: page ? 'Not Found' : null,
              ),
            );
          }
        };
        for (var i = 0; i < 3; i++) {
          await engine.pull();
        }
        check(await db.chatsDao.getChat('c1'))
            .which((it) => stays ? it.isNotNull() : it.isNull());
        if (passedOver) check(asked()).equals(page ? 3 : 2);
      },
    );
  }

  test('a conversation passed over is not given up while the server has it '
      'between two misses', () async {
    final generating = <String>{'c1'};
    final (fake, db, engine) = await start(isGenerating: generating.contains);
    fake
      ..addConversation('c1', updatedAt: now.subtract(const Duration(hours: 1)))
      ..addConversation('c2', updatedAt: now);
    await engine.pull();
    generating.clear();

    // Not found, found without its messages, not found, and there again.
    final answers = <(String, int)>[
      ('/api/convos/c1', 404),
      ('/api/messages/c1', 503),
      ('/api/convos/c1', 404),
    ];
    fake.beforeAnswer = (request) async {
      if (answers.firstOrNull case (final path, final status)
          when path == request.uri.path) {
        answers.removeAt(0);
        final options = RequestOptions(path: path);
        throw DioException.badResponse(
          statusCode: status,
          requestOptions: options,
          response: Response(requestOptions: options, statusCode: status),
        );
      }
    };
    for (var i = 0; i < 4; i++) {
      await engine.pull();
    }
    check(answers).isEmpty();
    check(await db.chatsDao.getChat('c1')).isNotNull();
  });

  test('a conversation listed again while a reply is written in it is not given '
      'up at the next miss', () async {
    final generating = <String>{'c1'};
    final (fake, db, engine) = await start(isGenerating: generating.contains);
    fake
      ..addConversation('c1', updatedAt: now.subtract(const Duration(hours: 1)))
      ..addConversation('c2', updatedAt: now);
    await engine.pull();

    var missing = true;
    fake.beforeAnswer = (request) async {
      if (missing && request.uri.path == '/api/convos/c1') {
        final options = RequestOptions(path: request.uri.path);
        throw DioException.badResponse(
          statusCode: 404,
          requestOptions: options,
          response: Response(requestOptions: options, statusCode: 404),
        );
      }
    };
    generating.clear();
    await engine.pull();
    generating.add('c1');
    fake.conversations['c1']!['updatedAt'] = now.toIso8601String();
    await engine.pull();
    // Behind the watermark again, which the newer chat moves.
    fake.addConversation('c3', updatedAt: now.add(const Duration(hours: 1)));
    await engine.pull();
    generating.clear();
    await engine.pull();
    missing = false;
    await engine.pull();
    check(await db.chatsDao.getChat('c1')).isNotNull();
  });
}
