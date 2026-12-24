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
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  test('a copy read before a conversation deleted elsewhere was found gone '
      'does not bring it back', () async {
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final now = DateTime.now().toUtc();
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
    );
    addTearDown(engine.close);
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
}
