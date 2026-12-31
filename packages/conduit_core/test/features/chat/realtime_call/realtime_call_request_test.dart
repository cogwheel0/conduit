import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// What the server is asked when the voice of a Realtime call hands a question
/// to the chat's model.
void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning,
  );
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final online in [true, false]) {
    test('the request says that it is spoken, '
        '${online ? 'at once' : 'also when it goes out later'}', () async {
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 100);
      final app = ChatApp(
        db,
        device,
        ChatSyncClient(server),
        online: online,
        answering: server,
      );
      addTearDown(app.container.dispose);
      final host = app.container.read(
        Provider((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})),
      );

      final turn = await host.delegate('When is low tide?', userVoice: const {});
      addTearDown(turn.close);
      await pumpEventQueue();
      if (!online) {
        check(app.web.featuresSent).isEmpty();
        app.goOnline();
      }
      await app.engine.drainNow();
      await pumpEventQueue();
      check(app.web.featuresSent.single)
          .isA<Map<String, dynamic>>()['voice']
          .equals(true);

      // A typed message in the same chat is not.
      await durableSend(app.container, 'And high tide?', null);
      await app.engine.drainNow();
      await pumpEventQueue();
      check(app.web.featuresSent).length.equals(2);
      check(app.web.featuresSent.last)
          .isA<Map<String, dynamic>>()['voice']
          .equals(false);
    });
  }
}
