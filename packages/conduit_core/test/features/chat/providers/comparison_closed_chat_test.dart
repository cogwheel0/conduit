import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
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
  Future<({ChatApp app, AppDatabase db})> rig() async {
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
    return (app: app, db: db);
  }

  test('a message to several models whose chat closes while it is being stored '
      'is sent, and not told as failed', () async {
    final (:app, :db) = await rig();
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

  for (final open in [false, true]) {
    test('a message to several models from ${open ? 'an open' : 'a new'} chat '
        'that is stored as the app ends is not in the draft too', () async {
      final (:app, :db) = await rig();
      if (open) {
        await durableSend(app.container, 'Any herons?', null);
        app.goOnline();
        await app.engine.drainNow();
        await pumpEventQueue();
        app.online = false;
      }
      final from = app.container.read(composerDraftContextProvider);
      check(from.store).isNotNull();
      // The app ends before what is kept of the press is gone.
      await db.customStatement(
        'CREATE TRIGGER ends BEFORE DELETE ON composer_drafts '
        "BEGIN SELECT RAISE(ABORT, 'The app ended.'); END",
      );
      final pressed = pressMessage(app.container, 'And egrets?');
      final handles = await pressed.during(
        () => durableCompareSend(
          app.container,
          'And egrets?',
          null,
          models: const [model1, model2],
        ),
      );
      check(handles.first.accepted).isTrue();
      await pumpEventQueue();
      check(await db.keepsSentWords(from.scope, from.chatId)).isTrue();
      await db.customStatement('DROP TRIGGER ends');

      final again = await ComposerDraftStore(db).read(from.scope, from.chatId);
      check(again ?? '').isEmpty();
      check([
        for (final row in await db.select(db.messages).get())
          if (row.content == 'And egrets?') row.role,
      ]).deepEquals(['user']);
    });
  }
}
