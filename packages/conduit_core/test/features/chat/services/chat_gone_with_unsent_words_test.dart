import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// A message written here in a chat that another device deletes on the server.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('the chat stays with the message, which shows that it was not sent, '
      'and Retry asks the server once', () async {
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
    final container = app.container;
    await app.pull();
    container
        .read(activeConversationProvider.notifier)
        .set(await container.read(loadConversationProvider('heron').future));

    // Open WebUI refuses a change of a chat it does not have.
    server.deleteChat('heron');
    client.terminalWriteIds.add('heron');
    await durableSend(container, 'Any egrets?', null);
    await app.engine.drainNow();
    await app.engine.reconcileNow();

    Future<List<String>> own() async => [
      for (final row in await db.messagesDao.getForChat('heron'))
        if (row.role == 'user') row.content,
    ];
    Future<Map<String, String>> queue() async => {
      for (final op in await db.select(db.outboxOps).get()) op.kind: op.status,
    };
    const refused = {
      'updateChat': OutboxStatus.failed,
      'requestCompletion': OutboxStatus.pending,
    };
    check(await own()).deepEquals(['Any egrets?']);
    check(await queue()).deepEquals(refused);

    final answer = (await db.messagesDao.getForChat('heron')).last.id;
    final shown = queuedCompletionInfoForMessageProvider(answer);
    container.listen(shown, (_, _) {});
    final info = (await container.read(shown.future))!;
    check(info.showsFailed).isTrue();

    final asked = client.updateChatCalls;
    await container.read(queuedCompletionActionsProvider).retry(info);
    await app.engine.drainNow();
    await app.engine.reconcileNow();

    check(client.updateChatCalls).equals(asked + 1);
    check(app.runner.asked).isEmpty();
    check(await own()).deepEquals(['Any egrets?']);
    check(await queue()).deepEquals(refused);
    check((await container.read(shown.future))!.showsFailed).isTrue();
  });
}
