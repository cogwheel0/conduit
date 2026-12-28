import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NoopSyncEngine extends SyncEngine {
  int databaseOwnedDrainCalls = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainNowForDatabase(AppDatabase database) async {
    databaseOwnedDrainCalls += 1;
  }
}

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<int> enqueueCompletionIn(
    AppDatabase database,
    String chatId,
    String assistantMessageId,
  ) {
    return database.transaction(
      () => database.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chatId,
        payload: {
          'assistantMessageId': assistantMessageId,
          'model': 'm',
          'toolIds': <String>[],
          'filterIds': null,
          'systemPrompt': null,
          'sessionIdOverride': null,
        },
      ),
    );
  }

  Future<int> enqueueCompletion(String chatId, String assistantMessageId) =>
      enqueueCompletionIn(db, chatId, assistantMessageId);

  Conversation conv(String id) => Conversation(
    id: id,
    title: 'C',
    createdAt: DateTime.now(),
    updatedAt: DateTime.now(),
    messages: const [],
  );

  // Awaits the first resolved (hasValue) emission of the autoDispose stream
  // provider, keeping it alive via the listen subscription.
  Future<QueuedCompletionInfo?> firstInfo(
    ProviderContainer container,
    String assistantId,
  ) async {
    final completer = Completer<QueuedCompletionInfo?>();
    final sub = container.listen(
      queuedCompletionInfoForMessageProvider(assistantId),
      (_, next) {
        if (next.hasValue && !completer.isCompleted) {
          completer.complete(next.value);
        }
      },
      fireImmediately: true,
    );
    addTearDown(sub.close);
    return completer.future.timeout(const Duration(seconds: 5));
  }

  // What the queue is when nothing of the chat is being sent any more is what
  // Retry goes by, whatever it was before.
  const later = 99999999999;
  Future<void> fails(int seq) => db.outboxDao.markFailedRetryable(
    seq,
    error: 'Connection closed',
    nextAttemptAt: later,
  );
  Future<void> refused(int seq) =>
      db.outboxDao.markParked(seq, error: 'Bad request');
  // The server's copy, which has no mark of this device's request.
  Future<void> answered(List<int> sent, {required String content}) async {
    await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
      MessagesCompanion(
        content: Value(content),
        payload: Value(
          jsonEncode({
            'id': 'a1',
            'role': 'assistant',
            'content': content,
            'done': true,
          }),
        ),
      ),
    );
    for (final seq in sent) {
      await db.outboxDao.markDone(seq);
    }
  }

  late void Function() rebuildClient;
  final orders =
      <
        String,
        ({
          Future<void> Function(int change, int request, int next)? before,
          Future<void> Function(int change, int request, int next) meanwhile,
          QueuedRetry says,
          bool answerGoes,
        })
      >{
        'the change fails': (
          before: null,
          meanwhile: (change, _, _) => fails(change),
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the change failed right before': (
          before: (change, _, _) => fails(change),
          meanwhile: (_, _, _) async {},
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the change is refused, and the one after it waits': (
          before: null,
          meanwhile: (change, _, next) async {
            await fails(next);
            await refused(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the changes arrive, and the answer is refused': (
          before: null,
          meanwhile: (change, request, next) async {
            await db.outboxDao.markDone(next);
            await refused(request);
            await db.outboxDao.markDone(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the changes arrive, and the answer fails': (
          before: null,
          meanwhile: (change, request, next) async {
            await db.outboxDao.markDone(next);
            await fails(request);
            await db.outboxDao.markDone(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the chat gets the id its server gave it': (
          before: null,
          meanwhile: (change, _, _) async {
            await IdRemapper(db).remapChat(
              localId: 'local:c1',
              serverId: 'c1',
              serverCreatedAt: 1,
              serverUpdatedAt: 1,
            );
            await fails(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the account\'s client is built anew': (
          before: null,
          meanwhile: (change, _, _) async {
            rebuildClient();
            await fails(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'the answer is taken back': (
          before: null,
          meanwhile: (change, _, _) async {
            await db.chatsDao.cancelQueuedCompletion(
              'local:c1',
              assistantMessageId: 'a1',
            );
            await fails(change);
          },
          says: QueuedRetry.notWaiting,
          answerGoes: false,
        ),
        'the answer goes out': (
          before: null,
          meanwhile: (change, request, next) async {
            await db.chatsDao.recordCompletionSubmitted(
              chatId: 'local:c1',
              messageId: 'a1',
            );
            await db.outboxDao.markDone(next);
            await db.outboxDao.markDone(request);
            await db.outboxDao.markDone(change);
          },
          says: QueuedRetry.asked,
          answerGoes: false,
        ),
        'the server took the request, which failed for good since': (
          before: null,
          meanwhile: (change, request, next) async {
            await db.chatsDao.recordCompletionSubmitted(
              chatId: 'local:c1',
              messageId: 'a1',
            );
            await db.outboxDao.markDone(next);
            await refused(request);
            await db.outboxDao.markDone(change);
          },
          says: QueuedRetry.asked,
          answerGoes: true,
        ),
        'a pull brings the finished answer': (
          before: null,
          meanwhile: (change, request, next) =>
              answered(content: 'High tide is at six.', [next, request, change]),
          says: QueuedRetry.asked,
          answerGoes: false,
        ),
        'a pull brings an answer that ended without words': (
          before: null,
          meanwhile: (change, request, next) =>
              answered(content: '', [next, request, change]),
          says: QueuedRetry.asked,
          answerGoes: false,
        ),
        'the answer, which a message follows, is taken back': (
          before: null,
          meanwhile: (change, _, _) async {
            await db.chatsDao.cancelQueuedCompletion(
              'local:c1',
              assistantMessageId: 'a1',
              followed: const {'a1'},
            );
            await fails(change);
          },
          says: QueuedRetry.notWaiting,
          answerGoes: false,
        ),
      };
  for (final MapEntry(key: order, value: at) in orders.entries) {
    test('Retry while a change of the chat is being sent, and $order', () async {
      const chatId = 'local:c1';
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: chatId,
              title: 'C',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'a1',
              chatId: chatId,
              role: 'assistant',
              content: '',
              orderIndex: 0,
              createdAt: 1,
              payload: '{"id":"a1","role":"assistant","content":""}',
            ),
          );
      Future<int> change(OutboxKind kind, Map<String, dynamic> payload) =>
          db.transaction(
            () => db.outboxDao.enqueue(
              kind: kind,
              chatId: chatId,
              payload: payload,
            ),
          );
      final first = await change(OutboxKind.updateChat, const {});
      final next = await change(OutboxKind.deleteMessages, const {
        kDeleteMessagesIdsKey: ['gone'],
      });
      final request = await enqueueCompletion(chatId, 'a1');
      // The second change shows nothing yet, so the answer doesn't know of it.
      for (final seq in [first, request]) {
        await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0);
      }
      final workerManager = WorkerManager(worker: const InlineWorkerPort());
      addTearDown(workerManager.dispose);
      final engine = _NoopSyncEngine();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => true),
          syncEngineProvider.overrideWith(() => engine),
          apiServiceProvider.overrideWith((ref) {
            final api = ApiService(
              serverConfig: const ServerConfig(
                id: 'server-1',
                name: 'Open WebUI',
                url: 'https://openwebui.example.com',
              ),
              workerManager: workerManager,
            );
            ref.onDispose(api.dispose);
            return api;
          }),
        ],
      );
      addTearDown(container.dispose);
      rebuildClient = () {
        final before = container.read(apiServiceProvider);
        container.invalidate(apiServiceProvider);
        check(container.read(apiServiceProvider)).not(
          (it) => it.identicalTo(before),
        );
      };
      container.read(activeConversationProvider.notifier).set(conv(chatId));
      check(
        (await db.outboxDao.claimNextRunnable(
          nowEpochSeconds: 1,
          busyChatIds: const {},
        ))?.seq,
      ).equals(first);
      final info = await firstInfo(container, 'a1');

      await at.before?.call(first, request, next);
      final retried = container
          .read(queuedCompletionActionsProvider)
          .retry(info!);
      await pumpEventQueue();
      await at.meanwhile(first, request, next);

      check(await retried).equals(at.says);
      final left = [
        for (final seq in [first, next, request])
          ?await db.outboxDao.opBySeq(seq),
      ];
      if (at.says == QueuedRetry.asked) {
        for (final op in left) {
          check(because: op.kind, op.status).equals(OutboxStatus.pending);
          check(because: op.kind, op.nextAttemptAt).isNotNull().isLessThan(later);
        }
      }
      check(left.any((op) => op.seq == request)).equals(at.answerGoes);
      check(engine.databaseOwnedDrainCalls).equals(at.answerGoes ? 1 : 0);
    });
  }
}
