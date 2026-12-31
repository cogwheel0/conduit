import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseFullConversationModel;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _config = ServerConfig(
  id: 'acct-a',
  name: 'Harbour',
  url: 'http://localhost:0',
);

class _NoSync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNow() async {}
}

/// Three turns, and with [again] a new answer to that question, 0 being the first
/// one edited.
Map<String, dynamic> _blob({int? again}) {
  final messages = <String, Map<String, dynamic>>{};
  void add(String id, String? parent) {
    messages[id] = {
      'id': id,
      'parentId': parent,
      'childrenIds': <String>[],
      'role': id.startsWith('q') ? 'user' : 'assistant',
      'content': 'Text of $id',
      'timestamp': 100 + messages.length,
      if (!id.startsWith('q')) ...{'model': 'tide-model', 'done': true},
    };
    if (parent != null) (messages[parent]!['childrenIds'] as List).add(id);
  }

  for (var turn = 1; turn <= 3; turn++) {
    add('q$turn', turn == 1 ? null : 'a${turn - 1}');
    add('a$turn', 'q$turn');
  }
  if (again == 0) add('q0', null);
  if (again != null) add('new', 'q$again');
  return {
    'title': 'Tides',
    'history': {
      'messages': messages,
      'currentId': again == null ? 'a3' : 'new',
    },
  };
}

/// What the chat's page shows from the press on Regenerate, or on Send of an edited
/// question, to the server's copy.
void main() {
  for (final (question, shown) in [
    (0, ['q0', 'new']),
    (1, ['q1', 'new']),
    (2, ['q1', 'a1', 'q2', 'new']),
    (3, ['q1', 'a1', 'q2', 'a2', 'q3', 'new']),
  ]) {
    test(
      question == 0
          ? 'the first question of three edited shows alone all the time'
          : 'question $question of three answered again shows under the turns '
                'before it all the time',
      () => onFakeTime(() async {
        final db = AppDatabase(NativeDatabase.memory());
        final server = FakeOpenWebUiServer(nowEpochSeconds: () => 300);
        final pull = PullSync(
          client: FakeSyncApiClient(server),
          db: db,
          locks: ConversationLocks(),
        );
        server.seedChat(id: 'c1', blob: _blob(), createdAt: 1, updatedAt: 200);
        await pull.pullChat('c1');
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            syncEngineProvider.overrideWith(_NoSync.new),
            socketServiceProvider.overrideWithValue(null),
            apiServiceProvider.overrideWithValue(
              ApiService(serverConfig: _config, workerManager: WorkerManager()),
            ),
          ],
        );
        try {
          final rows = <List<String>>[];
          container.listen(
            chatMessagesProvider,
            (_, messages) => rows.add([for (final m in messages) m.id]),
          );
          final chat = parseFullConversationModel(server.getChatById('c1')!);
          container.read(activeConversationProvider.notifier).set(chat);
          await pumpEventQueue();
          check(rows.last).deepEquals(['q1', 'a1', 'q2', 'a2', 'q3', 'a3']);

          final asked = parseFullConversationModel({
            ...server.getChatById('c1')!,
            'chat': _blob(again: question),
          }).messages;
          final answer = asked.last;
          final kept = question == 0
              ? [
                  // As a send makes it.
                  asked.first.copyWith(
                    metadata: {
                      'parentId': null,
                      'childrenIds': ['new'],
                    },
                  ),
                ]
              : chat.messages.take(question * 2 - 1).toList();
          final notifier = container.read(chatMessagesProvider.notifier)
            ..setMessages([
              ...kept,
              answer.copyWith(content: '', isStreaming: true),
            ]);
          rows.clear();
          notifier
            ..appendToLastMessage(answer.content)
            ..finishStreaming();
          await pumpEventQueue();
          await Future<void>.delayed(const Duration(seconds: 1));
          check(rows).isNotEmpty();
          check(rows).every((row) => row.deepEquals(shown));

          server.seedChat(
            id: 'c1',
            blob: _blob(again: question),
            createdAt: 1,
            updatedAt: 300,
          );
          await pull.pullChat('c1');
          await pumpEventQueue();
          check(rows).every((row) => row.deepEquals(shown));
        } finally {
          container.dispose();
          await Future<void>.delayed(Duration.zero);
          await db.close();
        }
      }),
    );
  }
}
