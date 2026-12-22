import 'dart:convert';
import 'dart:math' as math;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseFullConversationModel;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _chatId = 'chat-heron';

/// One copy of the chat as the server gives it: each answer's text, and its
/// `done` mark, or null for a server that writes none.
typedef _Copy = Map<String, ({String text, bool? done})>;

_Copy _one(String text, bool? done) => {'a1': (text: text, done: done)};

/// Gives [copies] in turn, the last one again once they run out, and only the
/// first while [tasks] has yet to say the answer's task ended.
class _Pulls extends SyncEngine {
  _Pulls(this.copies, this.tasks);

  final List<_Copy> copies;
  final _Tasks tasks;
  int count = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    final running = tasks.running.skip(tasks.asked).contains(true);
    final copy = copies[running ? 0 : math.min(count, copies.length - 1)];
    count += 1;
    return parseFullConversationModel(<String, dynamic>{
      'id': chatId,
      'title': 'Herons',
      'created_at': 1,
      'updated_at': 1,
      'chat': <String, dynamic>{
        'history': <String, dynamic>{
          'currentId': copy.keys.first,
          'messages': <String, dynamic>{
            'u1': <String, dynamic>{
              'id': 'u1',
              'parentId': null,
              'childrenIds': copy.keys.toList(),
              'role': 'user',
              'content': 'Herons?',
              'timestamp': 1,
            },
            for (final (slot, MapEntry(:key, :value)) in copy.entries.indexed)
              key: <String, dynamic>{
                'id': key,
                'parentId': 'u1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': value.text,
                'model': 'model-$slot',
                'modelIdx': slot,
                'timestamp': 2,
                'done': ?value.done,
              },
          },
        },
      },
    });
  }
}

/// Answers the chat's task list with [running] in turn, then with none; null
/// is a list that could not be read.
class _Tasks extends ApiService {
  _Tasks(this.running)
    : super(
        serverConfig: const ServerConfig(
          id: 'landing',
          name: 'Landing',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final List<bool?> running;
  int asked = 0;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    final now = asked < running.length ? running[asked] : false;
    asked += 1;
    if (now == null) throw StateError('no task list');
    return [if (now) 'task-1'];
  }
}

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  /// Collects the accepted answers [ids], and says how many copies that took
  /// and which answers it settled as never recovered.
  Future<({int pulls, List<String> failed})> collect({
    required List<_Copy> copies,
    List<bool?> running = const [],
    List<String> ids = const ['a1'],
    int runningChecks = 5,
  }) async {
    await db
        .into(db.chats)
        .insertOnConflictUpdate(
          ChatsCompanion.insert(
            id: _chatId,
            title: 'Herons',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
    for (final id in ids) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: _chatId,
              role: 'assistant',
              content: '',
              createdAt: 1,
              orderIndex: 1,
              payload: jsonEncode(<String, dynamic>{
                'id': id,
                'role': 'assistant',
                'content': '',
                'timestamp': 1,
              }),
            ),
          );
    }
    final api = _Tasks(running);
    final pulls = _Pulls(copies, api);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(api),
        syncEngineProvider.overrideWith(() => pulls),
      ],
    );
    addTearDown(container.dispose);
    final owner = captureOpenWebUiCompletionOwner(
      container,
      chatId: _chatId,
      database: db,
      api: api,
    );
    if (ids.length == 1) {
      await recoverSubmittedOpenWebUiCompletion(
        container,
        owner: owner,
        assistantMessageId: ids.single,
        recoveryAttempts: 3,
        recoveryDelay: Duration.zero,
        runningChecks: runningChecks,
      );
    } else {
      await recoverSubmittedOpenWebUiComparison(
        container,
        owner: owner,
        assistantMessageIds: ids,
        recoveryAttempts: 3,
        recoveryDelay: Duration.zero,
        runningChecks: runningChecks,
      );
    }
    return (
      pulls: pulls.count,
      failed: [
        for (final id in ids)
          if ((await db.messagesDao.getMessage(
            _chatId,
            id,
          ))!.payload.contains('could not confirm'))
            id,
      ],
    );
  }

  for (final (name, copies, running, pulls, failed) in [
    ('is done', [_one('Grey.', true)], <bool?>[], 1, <String>[]),
    ('has no mark (before 0.9)', [_one('Grey.', null)], [true], 1, []),
    (
      'is half written, then done',
      [_one('Gr', false), _one('Grey.', true)],
      [true, true],
      2,
      [],
    ),
    (
      'has no words yet for longer than the attempts last',
      [_one('', false), _one('Grey.', true)],
      [true, true, true, true],
      2,
      [],
    ),
    (
      'ended between its copy and the task list',
      [_one('Gr', false), _one('Grey.', true)],
      [false],
      2,
      [],
    ),
    (
      'was cut off by a restart, and never says done',
      [_one('Gr', false)],
      [false],
      2,
      [],
    ),
    (
      'never says done, on a server whose tasks cannot be read',
      [_one('Gr', false)],
      <bool?>[null, null, null],
      3,
      [],
    ),
    ('ended with nothing', [_one('', false)], [false, false, false], 3, ['a1']),
  ]) {
    test('an accepted answer that $name', () async {
      final got = await collect(copies: copies, running: running);
      check(got.failed).deepEquals(failed);
      check(got.pulls).equals(pulls);
    });
  }

  test('an answer still being written when the wait ends is left as it is, '
      'for a later copy', () async {
    final got = await collect(
      copies: [_one('Gr', false)],
      running: List.filled(50, true),
    );
    check(got.failed).isEmpty();
    // One copy, the checks, then the attempts left.
    check(got.pulls).equals(3);
  });

  test('a comparison waits for each answer still being written, and settles '
      'one a restart cut off with the words it has', () async {
    final got = await collect(
      ids: ['a1', 'a2'],
      copies: [
        {'a1': (text: 'Grey.', done: true), 'a2': (text: 'Wh', done: false)},
        {'a1': (text: 'Grey.', done: true), 'a2': (text: 'White.', done: true)},
      ],
      running: [true, true],
    );
    check(got.failed).isEmpty();
    check(got.pulls).equals(2);

    final cut = await collect(
      ids: ['b1', 'b2'],
      copies: [
        {'b1': (text: 'Grey.', done: true), 'b2': (text: 'Wh', done: false)},
      ],
    );
    check(cut.failed).isEmpty();
    check(cut.pulls).equals(2);
  });
}
