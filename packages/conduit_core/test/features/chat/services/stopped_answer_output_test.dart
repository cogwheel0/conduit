import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// An answer stopped on screen, where it holds only its text, while its stored
/// copy has the server's structured output.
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

  const output = [
    {
      'type': 'message',
      'id': 'item-1',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': 'Two herons.'},
      ],
    },
  ];

  for (final (shown, kept) in [
    ('Two herons.', true),
    ('Two herons. And an egret.', false),
  ]) {
    test('an answer stopped at "$shown" ${kept ? 'keeps' : 'loses'} the output '
        'the server has with "Two herons."', () async {
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 100)
        ..seedChat(
          id: 'c1',
          createdAt: 100,
          updatedAt: 100,
          blob: {
            'title': 'Herons',
            'history': {
              'currentId': 'a1',
              'messages': {
                'q1': {
                  'id': 'q1',
                  'parentId': null,
                  'childrenIds': ['a1'],
                  'role': 'user',
                  'content': 'Any herons?',
                  'timestamp': 100,
                },
                'a1': {
                  'id': 'a1',
                  'parentId': 'q1',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': 'Two herons.',
                  'output': output,
                  'isStreaming': true,
                  'timestamp': 100,
                },
              },
            },
          },
        );
      final client = ChatSyncClient(server);
      final app = ChatApp(db, device, client, online: true, answering: server);
      addTearDown(app.container.dispose);
      final chat = await PullSync(
        client: client,
        db: db,
        locks: app.container.read(chatLocksProvider),
      ).pullChat('c1');
      app.container.read(activeConversationProvider.notifier).set(chat);
      final notifier = app.container.read(chatMessagesProvider.notifier);
      notifier.setMessages([
        chat!.messages.first,
        chat.messages.last.copyWith(
          content: shown,
          output: null,
          isStreaming: true,
          metadata: {
            ...?chat.messages.last.metadata,
            kMessageModelIdxMetadataKey: 0,
          },
        ),
      ]);

      check(await notifier.settleStoppedSlotMessages(['a1'])).isTrue();
      final stored = jsonDecode(
        (await db.messagesDao.getMessage('c1', 'a1'))!.payload,
      ) as Map;
      check(stored['done']).equals(true);
      check(stored['output'] as List).deepEquals(kept ? output : const []);

      // Storing it asked for a drain already.
      await db.select(db.outboxOps).watch().firstWhere((ops) => ops.isEmpty);
      final onServer =
          (((server.getChatById('c1')!['chat'] as Map)['history']
                      as Map)['messages']
                  as Map)['a1']
              as Map;
      // Of one that says the same there nothing is saved.
      check(client.updates.isEmpty).equals(kept);
      check(onServer['content']).equals(shown);
      check(onServer['output'] as List).deepEquals(kept ? output : const []);
    });
  }
}
