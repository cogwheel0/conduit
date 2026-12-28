import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// The folder new chats go to is known only once the account's folders are
/// read, which can be while a first message is on its way.
void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning,
  );

  for (final compares in [false, true]) {
    test('a ${compares ? 'comparison' : 'message'} is shown in its chat, though '
        'new chats have got a folder since it was sent', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final app = ChatApp(
        db,
        device,
        ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
        online: false,
      );
      addTearDown(app.container.dispose);
      await app.container.read(modelsProvider.future);
      final folder = app.container.read(pendingFolderIdProvider.notifier);
      var filed = false;
      final sending = app.container.listen(chatMessagesProvider, (_, shown) {
        if (filed || shown.isEmpty) return;
        filed = true;
        // As once the account's folders are read: New Chat stays on show.
        scheduleMicrotask(() => folder.fileIn('boats'));
      });
      addTearDown(sending.close);
      compares
          ? await durableCompareSend(
              app.container,
              'Any herons?',
              null,
              models: const [model1, model2],
            )
          : await durableSend(app.container, 'Any herons?', null);
      check(filed).isTrue();
      final chat = app.container.read(activeConversationProvider);
      check(chat).isNotNull();
      check(app.container.read(chatMessagesProvider).first.content)
          .equals('Any herons?');
    });
  }
}
