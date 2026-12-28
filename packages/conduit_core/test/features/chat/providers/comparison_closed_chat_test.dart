import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

void main() {
  test('a message to several models whose chat closes while it is being stored '
      'is sent, and not told as failed', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final warns = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    final device = AppDatabase(NativeDatabase.memory());
    final app = ChatApp(
      db,
      device,
      ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
      online: false,
    );
    addTearDown(() async {
      app.container.dispose();
      await db.close();
      await device.close();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warns;
      PreferencesStore.debugReset();
    });
    await durableSend(app.container, 'Any herons?', null);
    // On the server by now: only such a chat takes several models.
    app.goOnline();
    await app.engine.drainNow();
    await pumpEventQueue();
    final chatId = app.container.read(activeConversationProvider)!.id;
    check(chatId).not((id) => id.startsWith('local:'));
    final storing = Completer<void>();
    final held = app.container
        .read(chatLocksProvider)
        .runExclusive(chatId, () => storing.future);

    final sending = durableCompareSend(
      app.container,
      'And egrets?',
      null,
      models: const [model1, model2],
    );
    await pumpEventQueue();
    app.container.dispose();
    storing.complete();
    await held;
    check(await sending).length.equals(2);

    final rows = await db.messagesDao.getForChat(chatId);
    final question = rows.singleWhere((row) => row.content == 'And egrets?');
    check([
      for (final row in rows)
        if (row.parentId == question.id) row.model,
    ]).unorderedEquals([model1.id, model2.id]);
  });
}
