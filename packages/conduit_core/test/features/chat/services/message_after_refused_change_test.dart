import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('a message sent after a refused change goes out with it at once, no '
      'sync asked for', () async {
    final server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
      ..seedChat(
        id: 'heron',
        blob: {
          'title': 'Herons',
          'history': {'messages': <String, dynamic>{}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
    final client = ChatSyncClient(server);
    final db = AppDatabase(NativeDatabase.memory());
    final device = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    addTearDown(device.close);
    final app = ChatApp(db, device, client, online: true);
    addTearDown(app.container.dispose);
    await app.pull();
    app.container
        .read(activeConversationProvider.notifier)
        .set(
          await app.container.read(loadConversationProvider('heron').future),
        );
    client.terminalWriteIds.add('heron');
    await db.chatsDao.patchChatParamsWithOutbox(
      'heron',
      set: const {'seed': 3},
      updatedAt: 2,
    );
    await app.engine.drainNow();
    check((await db.select(db.outboxOps).getSingle()).status)
        .equals(OutboxStatus.failed);

    client.terminalWriteIds.clear();
    await durableSend(app.container, 'Any egrets?', null);

    final sent = server.getChatById('heron')!['chat'] as Map;
    check(sent['params']).isA<Map>()['seed'].equals(3);
    check(app.runner.asked).length.equals(1);
    check(await db.select(db.outboxOps).get()).isEmpty();
  });
}
