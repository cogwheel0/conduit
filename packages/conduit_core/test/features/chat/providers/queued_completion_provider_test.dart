import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:conduit_core/sync/sync_api_client.dart' show kStaleParentError;
import 'package:test/test.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/conduit_core.dart';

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

class _DatabaseOwnedDrainBarrier extends SyncEngine {
  _DatabaseOwnedDrainBarrier(this._currentDatabase);

  final AppDatabase? Function() _currentDatabase;
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();
  int genericDrainCalls = 0;
  int databaseOwnedDrainCalls = 0;
  AppDatabase? expectedDatabase;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNow() async {
    genericDrainCalls += 1;
    if (!entered.isCompleted) entered.complete();
    await release.future;
    final activeDatabase = _currentDatabase();
    if (activeDatabase != null) {
      await activeDatabase.outboxDao.requeueParked(1, nowEpochSeconds: 123);
    }
  }

  @override
  Future<void> drainNowForDatabase(AppDatabase database) async {
    databaseOwnedDrainCalls += 1;
    expectedDatabase = database;
    if (!entered.isCompleted) entered.complete();
    await release.future;
    if (!identical(_currentDatabase(), database)) return;
  }
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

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

  ProviderContainer makeContainer({
    required bool online,
    required String chatId,
  }) {
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => online),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    return container;
  }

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

  Future<Map<String, QueuedCompletionInfo>> firstInfoMap(
    ProviderContainer container,
  ) async {
    final completer = Completer<Map<String, QueuedCompletionInfo>>();
    final sub = container.listen(queuedCompletionInfoByMessageProvider, (
      _,
      next,
    ) {
      if (next.hasValue && !completer.isCompleted) {
        completer.complete(next.value);
      }
    }, fireImmediately: true);
    addTearDown(sub.close);
    return completer.future.timeout(const Duration(seconds: 5));
  }

  test('a fresh pending completion is hidden even when offline '
      '(no premature retry/cancel banner on first send)', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    await enqueueCompletion(chatId, assistantId);

    // Offline (or connectivity still resolving): a brand-new, never-attempted
    // op must NOT surface the queued banner — it is "sending", not "queued".
    final container = makeContainer(online: false, chatId: chatId);
    check(await firstInfo(container, assistantId)).isNull();
  });

  // A chat's ops go out in order: an answer sent while its chat's update
  // has not gone out waits behind it, never tried itself, so on its own it
  // would show as still being written.
  test('an answer waiting behind its chat\'s unsent update shows as queued, '
      'not as being written', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final update = await db.transaction(
      () => db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
    );
    await enqueueCompletion(chatId, assistantId);
    // The drainer tried the update and found the device offline.
    await db.outboxDao.markOfflineDeferred(update, nextAttemptAt: 0);

    final container = makeContainer(online: false, chatId: chatId);
    final info = await firstInfo(container, assistantId);
    check(info).isNotNull()
      ..has((i) => i.phase, 'phase').equals(QueuedCompletionPhase.pending)
      ..has((i) => i.isOffline, 'isOffline').isTrue();
  });

  test('an answer behind an update that stalled shows as queued, with the '
      'update\'s error', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final update = await db.transaction(
      () => db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
    );
    await enqueueCompletion(chatId, assistantId);
    for (var i = 0; i < 2; i++) {
      await db.outboxDao.markFailedRetryable(
        update,
        error: 'Connection closed',
        nextAttemptAt: 1,
      );
    }

    final container = makeContainer(online: true, chatId: chatId);
    final info = await firstInfo(container, assistantId);
    check(info).isNotNull()
      ..has((i) => i.isOffline, 'isOffline').isFalse()
      ..has((i) => i.lastError, 'lastError').equals('Connection closed');
  });

  test('Retry on an answer held up by a parked update re-arms the update '
      'too', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final update = await db.transaction(
      () => db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
    );
    await enqueueCompletion(chatId, assistantId);
    await db.outboxDao.markParked(update, error: 'Bad request');
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(_NoopSyncEngine.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));

    final info = await firstInfo(container, assistantId);
    check(info).isNotNull().has((i) => i.blockedBySeq, 'blockedBySeq')
        .equals(update);

    await container.read(queuedCompletionActionsProvider).retry(info!);

    // Re-armed, the update can go out, and the answer after it.
    check(
      (await db.outboxDao.pendingForChat(chatId)).map((op) => op.seq),
    ).contains(update);
  });

  for (final (readWhileSent, failsFirst) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    test('Retry on an answer whose chat\'s update is being sent waits for that '
        'attempt, and has it go again at once when it fails, the answer read '
        '${readWhileSent ? 'meanwhile' : 'before'}'
        '${failsFirst ? ', Retry pressed right after' : ''}', () async {
      const chatId = 'c1';
      const assistantId = 'a1';
      final update = await db.transaction(
        () => db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
      );
      final request = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markOfflineDeferred(update, nextAttemptAt: 0);
      // It waits on its own account too.
      await db.outboxDao.markOfflineDeferred(request, nextAttemptAt: 0);
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => true),
          syncEngineProvider.overrideWith(_NoopSyncEngine.new),
        ],
      );
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(conv(chatId));
      var info = readWhileSent ? null : await firstInfo(container, assistantId);
      final sending = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: 1,
        busyChatIds: const {},
      );
      check(sending?.seq).equals(update);
      info ??= await firstInfo(container, assistantId);
      check(info?.blockedBySeq).equals(readWhileSent ? null : update);

      const later = 99999999999;
      Future<void> fails() => db.outboxDao.markFailedRetryable(
        update,
        error: 'Connection closed',
        nextAttemptAt: later,
      );
      if (failsFirst) await fails();
      final retried = container
          .read(queuedCompletionActionsProvider)
          .retry(info!);
      await pumpEventQueue();
      if (!failsFirst) await fails();
      await retried;

      final op = await db.outboxDao.opBySeq(update);
      check(op?.nextAttemptAt).isNotNull().isLessThan(later);
    });
  }

  test('an answer held up behind a request refused for its gone parent shows '
      'as that one does; Remove on it drops only its own request and answer, '
      'and removing the refused one lets the next go on', () async {
    const chatId = 'c1';
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: chatId,
            title: 'Herbs',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    for (final (index, id) in ['a0', 'a1', 'a2'].indexed) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: chatId,
              role: 'assistant',
              content: '',
              createdAt: index + 1,
              orderIndex: index,
              payload: '{}',
            ),
          );
    }
    final blocker = await enqueueCompletion(chatId, 'a0');
    await enqueueCompletion(chatId, 'a1');
    final next = await enqueueCompletion(chatId, 'a2');
    await db.outboxDao.markParked(blocker, error: kStaleParentError);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(_NoopSyncEngine.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    final heldInfo = await firstInfo(container, 'a1');
    check(heldInfo).isNotNull()
      ..has((i) => i.parentGone, 'parentGone').isTrue()
      ..has((i) => i.showsFailed, 'showsFailed').isTrue();

    Future<List<int>> ops() async => [
      for (final op in await db.select(db.outboxOps).get())
        if (op.kind == OutboxKind.requestCompletion.name) op.seq,
    ];
    Future<List<String>> answers() async => [
      for (final m in await db.select(db.messages).get()) m.id,
    ];
    final blockerBefore = await db.outboxDao.opBySeq(blocker);
    final refused = await firstInfo(container, 'a0');

    // Remove on the held-up answer: its own request and empty answer go;
    // the refused request is left exactly as it was.
    await container.read(queuedCompletionActionsProvider).cancel(heldInfo!);
    check(await ops()).deepEquals([blocker, next]);
    check(await answers()).unorderedEquals(['a0', 'a2']);
    final blockerAfter = await db.outboxDao.opBySeq(blocker);
    check(blockerAfter).isNotNull()
      ..has((op) => op.status, 'status').equals(blockerBefore!.status)
      ..has((op) => op.lastError, 'lastError').equals(kStaleParentError)
      ..has((op) => op.payload, 'payload').equals(blockerBefore.payload);

    // Remove on the refused one: the answer behind it goes on.
    await container.read(queuedCompletionActionsProvider).cancel(refused!);
    check(await ops()).deepEquals([next]);
    check(await answers()).deepEquals(['a2']);
    // First in its chat's queue now, and still pending: nothing holds it.
    check(
      await db.outboxDao.opBySeq(next),
    ).isNotNull().has((op) => op.status, 'status').equals(OutboxStatus.pending);
  });

  test('Retry read before an answer\'s blocker was refused for its gone '
      'parent leaves the blocker parked', () async {
    const chatId = 'c1';
    final blocker = await enqueueCompletion(chatId, 'a0');
    await enqueueCompletion(chatId, 'a1');
    await db.outboxDao.markParked(blocker, error: 'Bad request');
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(_NoopSyncEngine.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    final info = await firstInfo(container, 'a1');
    check(info)
        .isNotNull()
        .has((i) => i.blockedBySeq, 'blockedBySeq')
        .equals(blocker);
    await db.outboxDao.markParked(blocker, error: kStaleParentError);

    final actions = container.read(queuedCompletionActionsProvider);
    await actions.retry(info!);
    await actions.retryWithoutReasoningEffort(info);

    final op = await db.outboxDao.opBySeq(blocker);
    check(op?.status).equals(OutboxStatus.failed);
    check(op?.lastError).equals(kStaleParentError);
  });

  test('Retry on an answer behind a failed change of its chat leaves that '
      'change as it was asked for', () async {
    const chatId = 'c1';
    final change = await db.transaction(
      () => db.outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: chatId,
        payload: const {'v': 2, 'titleEdit': true},
      ),
    );
    await enqueueCompletion(chatId, 'a1');
    await db.outboxDao.markParked(change, error: 'Bad request');
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(_NoopSyncEngine.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    final info = await firstInfo(container, 'a1');
    check(info)
        .isNotNull()
        .has((i) => i.blockedBySeq, 'blockedBySeq')
        .equals(change);

    await container.read(queuedCompletionActionsProvider).retry(info!);

    final op = await db.outboxDao.opBySeq(change);
    check(op?.status).equals(OutboxStatus.pending);
    check(ChatUpdateEdits.decode(op!.payload).title).isTrue();
  });

  test('Retry read before the server refused a request for its gone parent '
      'does not send it again', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final seq = await enqueueCompletion(chatId, assistantId);
    await db.outboxDao.markParked(seq, error: 'Bad request');
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(_NoopSyncEngine.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    final info = await firstInfo(container, assistantId);
    check(info).isNotNull().has((i) => i.parentGone, 'parentGone').isFalse();
    // Sent again meanwhile, and refused: the message it follows is gone.
    await db.outboxDao.markParked(seq, error: kStaleParentError);

    final actions = container.read(queuedCompletionActionsProvider);
    await actions.retry(info!);
    await actions.retryWithoutReasoningEffort(info);

    final op = await db.outboxDao.opBySeq(seq);
    check(op?.status).equals(OutboxStatus.failed);
    check(op?.lastError).equals(kStaleParentError);
  });

  // Once the connection is gone the drainer tries nothing until it is back,
  // so an op that failed once waits for it.
  for (final online in [true, false]) {
    test(
      'an answer behind an update tried only once shows '
      '${online ? 'nothing yet' : 'as queued once the connection is gone'}',
      () async {
        const chatId = 'c1';
        const assistantId = 'a1';
        final update = await db.transaction(
          () =>
              db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
        );
        await enqueueCompletion(chatId, assistantId);
        await db.outboxDao.markFailedRetryable(
          update,
          error: 'Connection closed',
          nextAttemptAt: 1,
        );

        final container = makeContainer(online: online, chatId: chatId);
        final info = await firstInfo(container, assistantId);
        if (online) {
          check(info).isNull();
        } else {
          check(info).isNotNull()
            ..has((i) => i.blockedBySeq, 'blockedBySeq').equals(update)
            ..has((i) => i.isOffline, 'isOffline').isTrue();
        }
      },
    );
  }

  test('an offline-deferred completion surfaces the banner', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final seq = await enqueueCompletion(chatId, assistantId);
    // The drainer attempted it and found the device offline.
    await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0);

    final container = makeContainer(online: false, chatId: chatId);
    final info = await firstInfo(container, assistantId);
    check(info).isNotNull().has((i) => i.isOffline, 'isOffline').isTrue();
    check(info)
        .isNotNull()
        .has((i) => i.phase, 'phase')
        .equals(QueuedCompletionPhase.pending);
  });

  test(
    'one chat-scoped emission includes only its queued assistants',
    () async {
      const chatId = 'c1';
      final firstSeq = await enqueueCompletion(chatId, 'a1');
      final secondSeq = await enqueueCompletion(chatId, 'a2');
      final otherChatSeq = await enqueueCompletion(
        'c2',
        'other-chat-assistant',
      );
      await db.outboxDao.markOfflineDeferred(firstSeq, nextAttemptAt: 0);
      await db.outboxDao.markOfflineDeferred(secondSeq, nextAttemptAt: 0);
      await db.outboxDao.markOfflineDeferred(otherChatSeq, nextAttemptAt: 0);

      final container = makeContainer(online: false, chatId: chatId);
      final infos = await firstInfoMap(container);

      check(infos.keys.toSet()).deepEquals(<String>{'a1', 'a2'});
      check(infos['a1']?.seq).equals(firstSeq);
      check(infos['a2']?.seq).equals(secondSeq);
      check(infos.containsKey('other-chat-assistant')).isFalse();
    },
  );

  test(
    'a parked (failed) completion surfaces the banner even online',
    () async {
      const chatId = 'c1';
      const assistantId = 'a1';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markParked(seq, error: 'boom');

      final container = makeContainer(online: true, chatId: chatId);
      final info = await firstInfo(container, assistantId);
      check(info)
          .isNotNull()
          .has((i) => i.phase, 'phase')
          .equals(QueuedCompletionPhase.failed);
    },
  );

  // Once the connection is gone the drainer tries nothing until it is back,
  // so the retry that hides a single failure online waits for it.
  for (final online in [true, false]) {
    test(
      'a single transient retry (attempts=1) '
      '${online ? 'stays hidden — no flash on the cold-connection first send' : 'shows as queued once the connection is gone'}',
      () async {
        const chatId = 'c1';
        const assistantId = 'a1';
        final seq = await enqueueCompletion(chatId, assistantId);
        // First attempt failed transiently (e.g. cold connection); auto-retry
        // scheduled with backoff. attempts -> 1, non-offline error.
        await db.outboxDao.markFailedRetryable(
          seq,
          error: 'Connection closed',
          nextAttemptAt: 1,
        );

        final container = makeContainer(online: online, chatId: chatId);
        final info = await firstInfo(container, assistantId);
        if (online) {
          check(info).isNull();
        } else {
          check(info).isNotNull()
            ..has((i) => i.isOffline, 'isOffline').isTrue()
            ..has((i) => i.lastError, 'lastError').equals('Connection closed');
        }
      },
    );
  }

  test('a stalled completion (attempts >= 2) surfaces the banner', () async {
    const chatId = 'c1';
    const assistantId = 'a1';
    final seq = await enqueueCompletion(chatId, assistantId);
    await db.outboxDao.markFailedRetryable(
      seq,
      error: 'Connection closed',
      nextAttemptAt: 1,
    );
    await db.outboxDao.markFailedRetryable(
      seq,
      error: 'Connection closed',
      nextAttemptAt: 1,
    );

    final container = makeContainer(online: true, chatId: chatId);
    check(await firstInfo(container, assistantId)).isNotNull();
  });

  test(
    'a colliding native Hermes shell never surfaces an OWUI queue',
    () async {
      const chatId = 'local:hermes_queued-collision';
      const assistantId = 'assistant-collision';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0);
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => false),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(markNativeHermesConversation(conv(chatId)));

      check(await firstInfo(container, assistantId)).isNull();
    },
  );

  test(
    'stale OWUI cancel cannot mutate a colliding native Hermes shell',
    () async {
      const chatId = 'local:hermes_stale-queued-collision';
      const assistantId = 'assistant-collision';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0);
      final container = makeContainer(online: false, chatId: chatId);
      final info = await firstInfo(container, assistantId);
      check(info).isNotNull();
      final assistant = ChatMessage(
        id: assistantId,
        role: 'assistant',
        content: 'Native answer',
        timestamp: DateTime.now(),
      );
      final native = markNativeHermesConversation(
        conv(chatId).copyWith(messages: <ChatMessage>[assistant]),
      );
      container.read(activeConversationProvider.notifier).set(native);
      container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
        assistant,
      ]);

      final removed = await container
          .read(queuedCompletionActionsProvider)
          .cancel(info!);

      check(removed).equals(1);
      check(identical(container.read(activeConversationProvider), native))
          .isTrue();
      check(
        isNativeHermesConversation(container.read(activeConversationProvider)),
      ).isTrue();
      check(container.read(chatMessagesProvider)).single
          .has((message) => message.id, 'id')
          .equals(assistantId);
    },
  );

  test(
    'stale database A retry and cancel cannot mutate colliding database B',
    () async {
      const chatId = 'same-chat';
      const assistantId = 'same-assistant';
      final previousWarningSetting =
          driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(() {
        driftRuntimeOptions.dontWarnAboutMultipleDatabases =
            previousWarningSetting;
      });
      final databaseB = AppDatabase(NativeDatabase.memory());
      addTearDown(databaseB.close);

      final seqA = await enqueueCompletionIn(db, chatId, assistantId);
      final seqB = await enqueueCompletionIn(databaseB, chatId, assistantId);
      check(seqA).equals(1);
      check(seqB).equals(1);
      await db.outboxDao.markParked(seqA, error: 'database-a');
      await databaseB.outboxDao.markParked(seqB, error: 'database-b');

      var currentDatabase = db;
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => currentDatabase),
          isOnlineProvider.overrideWith((ref) => true),
        ],
      );
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(conv(chatId));

      final staleInfo = await firstInfo(container, assistantId);
      check(staleInfo).isNotNull();
      final actions = container.read(queuedCompletionActionsProvider);
      final beforeA = (await db.select(db.outboxOps).get()).single;
      final beforeB =
          (await databaseB.select(databaseB.outboxOps).get()).single;

      currentDatabase = databaseB;
      container.invalidate(appDatabaseProvider);
      check(container.read(appDatabaseProvider)).identicalTo(databaseB);

      await actions.retry(staleInfo!);
      check(await actions.cancel(staleInfo)).equals(0);

      check((await db.select(db.outboxOps).get()).single).equals(beforeA);
      check((await databaseB.select(databaseB.outboxOps).get()).single)
          .equals(beforeB);
    },
  );

  test(
    'same-database auth-session switch invalidates queued actions',
    () async {
      const chatId = 'same-chat';
      const assistantId = 'same-assistant';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markParked(seq, error: 'account-a');
      var authSessionEpoch = Object();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => true),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => authSessionEpoch,
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(conv(chatId));

      final staleInfo = await firstInfo(container, assistantId);
      check(staleInfo).isNotNull();
      final before = (await db.select(db.outboxOps).get()).single;
      final actions = container.read(queuedCompletionActionsProvider);

      authSessionEpoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);

      await actions.retry(staleInfo!);
      check(await actions.cancel(staleInfo)).equals(0);
      check((await db.select(db.outboxOps).get()).single).equals(before);
    },
  );

  test(
    'auth-session switch at retry admission rolls the DAO write back',
    () async {
      const chatId = 'same-chat';
      const assistantId = 'same-assistant';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markParked(seq, error: 'account-a');
      var authSessionEpoch = Object();
      final entered = Completer<void>();
      final release = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => true),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => authSessionEpoch,
          ),
          queuedCompletionMutationAdmissionProvider.overrideWithValue(() async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(conv(chatId));
      final info = await firstInfo(container, assistantId);
      check(info).isNotNull();
      final before = (await db.select(db.outboxOps).get()).single;

      final retry = container
          .read(queuedCompletionActionsProvider)
          .retry(info!);
      await entered.future.timeout(const Duration(seconds: 5));
      authSessionEpoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      release.complete();
      await retry;

      check((await db.select(db.outboxOps).get()).single).equals(before);
    },
  );

  test(
    'auth-session switch at cancel admission rolls the DAO write back',
    () async {
      const chatId = 'same-chat';
      const assistantId = 'same-assistant';
      final seq = await enqueueCompletion(chatId, assistantId);
      await db.outboxDao.markParked(seq, error: 'account-a');
      var authSessionEpoch = Object();
      final entered = Completer<void>();
      final release = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          isOnlineProvider.overrideWith((ref) => true),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => authSessionEpoch,
          ),
          queuedCompletionMutationAdmissionProvider.overrideWithValue(() async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(conv(chatId));
      final info = await firstInfo(container, assistantId);
      check(info).isNotNull();
      final before = (await db.select(db.outboxOps).get()).single;

      final cancel = container
          .read(queuedCompletionActionsProvider)
          .cancel(info!);
      await entered.future.timeout(const Duration(seconds: 5));
      authSessionEpoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      release.complete();

      check(await cancel).equals(0);
      check((await db.select(db.outboxOps).get()).single).equals(before);
    },
  );

  test('retry cannot drain the new database after a switch at the drain '
      'barrier', () async {
    const chatId = 'same-chat';
    const assistantId = 'same-assistant';
    final previousWarningSetting =
        driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(() {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases =
          previousWarningSetting;
    });
    final databaseB = AppDatabase(NativeDatabase.memory());
    addTearDown(databaseB.close);

    final seqA = await enqueueCompletionIn(db, chatId, assistantId);
    final seqB = await enqueueCompletionIn(databaseB, chatId, assistantId);
    check(seqA).equals(1);
    check(seqB).equals(1);
    await db.outboxDao.markParked(seqA, error: 'database-a');
    await databaseB.outboxDao.markParked(seqB, error: 'database-b');
    final beforeB = (await databaseB.select(databaseB.outboxOps).get()).single;

    var currentDatabase = db;
    final drainBarrier = _DatabaseOwnedDrainBarrier(() => currentDatabase);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => currentDatabase),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(() => drainBarrier),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));
    final info = await firstInfo(container, assistantId);
    check(info).isNotNull();

    final retry = container.read(queuedCompletionActionsProvider).retry(info!);
    await drainBarrier.entered.future.timeout(const Duration(seconds: 5));

    currentDatabase = databaseB;
    container.invalidate(appDatabaseProvider);
    check(container.read(appDatabaseProvider)).identicalTo(databaseB);
    drainBarrier.release.complete();
    await retry;

    check(drainBarrier.databaseOwnedDrainCalls).equals(1);
    check(drainBarrier.genericDrainCalls).equals(0);
    check(drainBarrier.expectedDatabase).identicalTo(db);
    check((await databaseB.select(databaseB.outboxOps).get()).single)
        .equals(beforeB);
  });

  test('ApiService identity churn without an auth-epoch change republishes a '
      'current snapshot so retry still executes', () async {
    const chatId = 'same-chat';
    const assistantId = 'same-assistant';
    final seq = await enqueueCompletion(chatId, assistantId);
    await db.outboxDao.markParked(seq, error: 'boom');

    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    addTearDown(workerManager.dispose);
    ApiService buildApi() {
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Open WebUI',
          url: 'https://openwebui.example.com',
        ),
        workerManager: workerManager,
      );
      addTearDown(api.dispose);
      return api;
    }

    var currentApi = buildApi();
    final syncEngine = _NoopSyncEngine();
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => true),
        apiServiceProvider.overrideWith((ref) => currentApi),
        syncEngineProvider.overrideWith(() => syncEngine),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conv(chatId));

    final staleInfo = await firstInfo(container, assistantId);
    check(staleInfo).isNotNull();

    // Recreate the ApiService with no auth-epoch transition, as happens for
    // ref.invalidate(apiServiceProvider) during an auth-state rollback or a
    // logout-fence toggle. The stale snapshot must stay fenced out, but the
    // provider must republish a fresh snapshot whose actions work.
    currentApi = buildApi();
    container.invalidate(apiServiceProvider);
    check(container.read(apiServiceProvider)).identicalTo(currentApi);

    final before = (await db.select(db.outboxOps).get()).single;
    final actions = container.read(queuedCompletionActionsProvider);
    await actions.retry(staleInfo!);
    check((await db.select(db.outboxOps).get()).single).equals(before);
    check(syncEngine.databaseOwnedDrainCalls).equals(0);

    // Wait for the rebuilt stream to publish an info owned by the new
    // ApiService identity (distinct ownership token from the stale one).
    final freshCompleter = Completer<QueuedCompletionInfo>();
    final sub = container.listen(
      queuedCompletionInfoForMessageProvider(assistantId),
      (_, next) {
        final info = next.hasValue ? next.value : null;
        if (info != null && info != staleInfo && !freshCompleter.isCompleted) {
          freshCompleter.complete(info);
        }
      },
      fireImmediately: true,
    );
    addTearDown(sub.close);
    final freshInfo = await freshCompleter.future.timeout(
      const Duration(seconds: 5),
    );

    await actions.retry(freshInfo);

    final after = (await db.select(db.outboxOps).get()).single;
    check(after.status).equals(OutboxStatus.pending);
    check(syncEngine.databaseOwnedDrainCalls).equals(1);
  });

  test('queued actions retain their Ref across an async boundary', () async {
    final container = makeContainer(online: true, chatId: 'c1');
    final actions = container.read(queuedCompletionActionsProvider);

    await Future<void>.delayed(Duration.zero);

    check(container.read(queuedCompletionActionsProvider)).identicalTo(actions);
  });

  Future<int> enqueueCompletionWithSnapshot(
    String chatId,
    String assistantMessageId,
    OpenWebUiChatSettingsSnapshot snapshot,
  ) {
    return db.transaction(
      () => db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chatId,
        payload: {
          'assistantMessageId': assistantMessageId,
          'model': 'm',
          'toolIds': <String>[],
          'filterIds': null,
          'systemPrompt': null,
          'sessionIdOverride': null,
          'chatSettings': snapshot.toJson(),
        },
      ),
    );
  }

  group('surfaced info carries the snapshot-frozen reasoning effort (#779)', () {
    test('a parked completion exposes the effort frozen in its snapshot', () async {
      final seq = await enqueueCompletionWithSnapshot(
        'c1',
        'a1',
        OpenWebUiChatSettingsSnapshot(
          params: const {'reasoning_effort': 'high'},
        ),
      );
      await db.outboxDao.markParked(seq, error: 'rejected reasoning_effort');

      final info = await firstInfo(
        makeContainer(online: true, chatId: 'c1'),
        'a1',
      );
      check(info)
          .isNotNull()
          .has((i) => i.frozenReasoningEffort, 'frozenReasoningEffort')
          .equals('high');
      // The chat's value never reaches a model that does not advertise
      // support (issue #611).
      check(info)
          .isNotNull()
          .has(
            (i) => i.frozenPickedReasoningEffort,
            'frozenPickedReasoningEffort',
          )
          .isNull();
    });

    test('the picker value is kept apart for an undeclared model', () async {
      // A model that does not advertise support is sent only the picker's
      // value, while one that does is sent the chat's over it.
      final seq = await enqueueCompletionWithSnapshot(
        'c1',
        'a1',
        OpenWebUiChatSettingsSnapshot(
          params: const {'reasoning_effort': 'high'},
          reasoningEffort: 'low',
        ),
      );
      await db.outboxDao.markParked(seq, error: 'rejected reasoning_effort');

      final info = await firstInfo(
        makeContainer(online: true, chatId: 'c1'),
        'a1',
      );
      check(info)
          .isNotNull()
          .has((i) => i.frozenReasoningEffort, 'frozenReasoningEffort')
          .equals('high');
      check(info)
          .isNotNull()
          .has(
            (i) => i.frozenPickedReasoningEffort,
            'frozenPickedReasoningEffort',
          )
          .equals('low');
    });

    test(
      'a frozen automatic effort — as left by a prior without-effort '
      'recovery — exposes nothing',
      () async {
        final seq = await enqueueCompletionWithSnapshot(
          'c1',
          'a1',
          OpenWebUiChatSettingsSnapshot(
            params: const {'temperature': 0.5, 'reasoning_effort': 'automatic'},
          ),
        );
        await db.outboxDao.markParked(seq, error: 'rejected reasoning_effort');

        final info = await firstInfo(
          makeContainer(online: true, chatId: 'c1'),
          'a1',
        );
        check(info)
            .isNotNull()
            .has((i) => i.frozenReasoningEffort, 'frozenReasoningEffort')
            .isNull();
      },
    );

    test('a default saved on the chat outranks the admitted pick', () async {
      // Picking Automatic saves null on the chat; no model is then sent the
      // picker's value, so nothing frozen can be what the provider rejected.
      final seq = await enqueueCompletionWithSnapshot(
        'c1',
        'a1',
        OpenWebUiChatSettingsSnapshot(
          params: const {'reasoning_effort': null},
          reasoningEffort: 'high',
        ),
      );
      await db.outboxDao.markParked(seq, error: 'rejected reasoning_effort');

      final info = await firstInfo(
        makeContainer(online: true, chatId: 'c1'),
        'a1',
      );
      check(info)
          .isNotNull()
          .has(
            (i) => i.frozenPickedReasoningEffort,
            'frozenPickedReasoningEffort',
          )
          .isNull();
    });

    test('the admitted picker value counts when the chat params hold none', () async {
      final seq = await enqueueCompletionWithSnapshot(
        'c1',
        'a1',
        OpenWebUiChatSettingsSnapshot(reasoningEffort: 'minimal'),
      );      await db.outboxDao.markParked(seq, error: 'rejected reasoning_effort');

      final info = await firstInfo(
        makeContainer(online: true, chatId: 'c1'),
        'a1',
      );
      check(info)
          .isNotNull()
          .has((i) => i.frozenReasoningEffort, 'frozenReasoningEffort')
          .equals('minimal');
    });

    test('a pending completion exposes no frozen effort', () async {
      final seq = await enqueueCompletionWithSnapshot(
        'c1',
        'a1',
        OpenWebUiChatSettingsSnapshot(
          params: const {'reasoning_effort': 'high'},
        ),
      );
      await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0);

      final info = await firstInfo(
        makeContainer(online: false, chatId: 'c1'),
        'a1',
      );
      check(info)
          .isNotNull()
          .has((i) => i.phase, 'phase')
          .equals(QueuedCompletionPhase.pending);
      check(info)
          .isNotNull()
          .has((i) => i.frozenReasoningEffort, 'frozenReasoningEffort')
          .isNull();
    });
  });

  test('an info held up by another op differs from one that is not', () {
    // A row is rebuilt only when its info changes: which op holds it up
    // is part of that, or Retry would act on a stale blocker.
    final owner = Object();
    QueuedCompletionInfo info({int? blockedBySeq}) => QueuedCompletionInfo(
      databaseOwner: owner,
      seq: 2,
      chatId: 'c1',
      scopedChatId: 'c1',
      assistantMessageId: 'a1',
      phase: QueuedCompletionPhase.pending,
      isOffline: false,
      blockedBySeq: blockedBySeq,
    );

    check(info(blockedBySeq: 1)).not((it) => it.equals(info()));
    check(info(blockedBySeq: 1)).equals(info(blockedBySeq: 1));
    check(info(blockedBySeq: 1).hashCode)
        .equals(info(blockedBySeq: 1).hashCode);
  });

  group('queuedCompletionDisplaysOf', () {
    const ask = OutboxKind.requestCompletion;
    var seq = 0;
    final held = tailscaleHeldError(
      const TailscaleRouteRefused(TailscaleRefusalReason.off, always: true),
    );
    OutboxOp op(
      OutboxKind kind, {
      String chatId = 'c1',
      String? answer,
      String status = OutboxStatus.pending,
      int attempts = 0,
      String? lastError,
      bool submitted = false,
      bool stopped = false,
    }) => OutboxOp(
      seq: ++seq,
      kind: kind.name,
      chatId: chatId,
      payload: answer == null
          ? '{}'
          : jsonEncode(
              RequestCompletionPayload(
                assistantMessageId: answer,
                model: 'gpt',
                submitted: submitted,
                stopped: stopped,
              ).toJson(),
            ),
      status: status,
      attempts: attempts,
      lastError: lastError,
    );

    // What two answers of one chat are at, by what the first one's request is
    // at. The second goes out only once the first has ended.
    for (final (name, first, state) in <(String, OutboxOp, AnswerState?)>[
      ('on its way', op(ask, answer: 'a1'), AnswerState.written),
      (
        'being sent',
        op(ask, answer: 'a1', status: OutboxStatus.inFlight),
        AnswerState.written,
      ),
      (
        'taken by the server',
        op(ask, answer: 'a1', submitted: true, lastError: 'later'),
        AnswerState.written,
      ),
      (
        'failed once',
        op(ask, answer: 'a1', attempts: 1, lastError: 'boom'),
        AnswerState.written,
      ),
      (
        'failed twice',
        op(ask, answer: 'a1', attempts: 2, lastError: 'boom'),
        AnswerState.waiting,
      ),
      (
        'offline',
        op(ask, answer: 'a1', lastError: 'offline'),
        AnswerState.waiting,
      ),
      (
        'given up on',
        op(ask, answer: 'a1', status: OutboxStatus.failed, attempts: 5),
        AnswerState.waiting,
      ),
      (
        'stopped as it was sent',
        op(ask, answer: 'a1', status: OutboxStatus.inFlight, stopped: true),
        null,
      ),
      (
        'stopped as it was sent a third time, before a restart',
        op(ask, answer: 'a1', attempts: 2, lastError: 'boom', stopped: true),
        null,
      ),
    ]) {
      test('an answer whose request is $name, and one asked behind it', () {
        final ops = [first, op(ask, answer: 'a2')];
        check(answerStates(ops, isOnline: true)).deepEquals({
          'c1': {'a1': ?state, 'a2': AnswerState.waiting},
        });
        final offered = queuedCompletionDisplaysOf(ops, isOnline: true);
        check(offered).containsKey('a2');
        // Retry and Cancel stand by an answer that waits, and no other.
        check(offered.containsKey('a1')).equals(state == AnswerState.waiting);
      });
    }

    for (final newer in [
      null,
      OutboxStatus.failed,
      OutboxStatus.pending,
      OutboxStatus.inFlight,
    ]) {
      final again = newer != null && newer != OutboxStatus.failed;
      test('an answer behind a refused change, with '
          '${newer == null ? 'none' : 'one $newer'} after it, '
          '${again ? 'is queued' : 'was not sent'}', () {
        final shown = queuedCompletionDisplaysOf([
          op(OutboxKind.updateChat, status: OutboxStatus.failed),
          op(ask, answer: 'a1'),
          if (newer != null) op(OutboxKind.updateChat, status: newer),
          op(OutboxKind.updateChat, chatId: 'c2'),
        ], isOnline: true);
        check(shown['a1']!.showsFailed).equals(!again);
      });
    }

    test('an op sending now holds nothing up; a parked one holds up the '
        'answers after it in its chat only', () {
      final shown = queuedCompletionDisplaysOf([
        op(
          OutboxKind.updateChat,
          status: OutboxStatus.inFlight,
          attempts: 3,
          lastError: 'boom',
        ),
        op(OutboxKind.requestCompletion, answer: 'a1'),
        op(
          OutboxKind.requestCompletion,
          chatId: 'c2',
          answer: 'a2',
          status: OutboxStatus.failed,
          attempts: 5,
          lastError: 'nope',
        ),
        op(OutboxKind.requestCompletion, chatId: 'c2', answer: 'a3'),
        op(OutboxKind.requestCompletion, chatId: 'c3', answer: 'a4'),
        // Held until Tailscale connects: waiting, online too, as an offline
        // one does, and holding up the answers after it.
        op(
          OutboxKind.requestCompletion,
          chatId: 'c4',
          answer: 'a5',
          lastError: held,
        ),
        op(OutboxKind.updateChat, chatId: 'c5', lastError: held),
        op(OutboxKind.requestCompletion, chatId: 'c5', answer: 'a6'),
      ], isOnline: true);

      check(shown.keys.toSet()).deepEquals({'a2', 'a3', 'a5', 'a6'});
      check(shown['a2']!.isFailed).isTrue();
      check(shown['a3']!)
        ..has((d) => d.isFailed, 'isFailed').isFalse()
        ..has((d) => d.lastError, 'lastError').equals('nope');
      check(shown['a5']!.isFailed).isFalse();
      check(shown['a6']!.isFailed).isFalse();
    });

    test('a stuck note or folder op sharing a chat\'s id, or a parked message '
        'delete, holds none of its answers up', () {
      // Notes and folders run in their own domains; their ids are not kept
      // apart from chats' in the outbox. A parked message delete holds up no
      // later op of its chat.
      final shown = queuedCompletionDisplaysOf([
        op(
          OutboxKind.noteUpdate,
          status: OutboxStatus.failed,
          attempts: 5,
          lastError: 'nope',
        ),
        op(OutboxKind.folderUpsert, attempts: 3, lastError: 'boom'),
        op(
          OutboxKind.deleteMessages,
          status: OutboxStatus.failed,
          attempts: 1,
          lastError: 'forbidden',
        ),
        op(OutboxKind.requestCompletion, answer: 'a1'),
      ], isOnline: true);

      check(shown).isEmpty();
    });

    test('an answer the server has accepted is not shown as queued while its '
        'request waits to look for it again, offline too', () {
      final waiting = op(
        OutboxKind.requestCompletion,
        answer: 'a1',
        lastError: 'offline',
      );
      check(queuedCompletionDisplaysOf([waiting], isOnline: false))
          .containsKey('a1');
      final accepted = waiting.copyWith(
        payload: jsonEncode({
          ...jsonDecode(waiting.payload) as Map<String, dynamic>,
          'submitted': true,
        }),
      );
      check(queuedCompletionDisplaysOf([accepted], isOnline: false)).isEmpty();
    });

    test('an answer whose request is being sent now is not shown as queued, '
        'however it fared before', () {
      // Retry and Cancel only reach a pending op: shown, they would do
      // nothing while this one is sent.
      final shown = queuedCompletionDisplaysOf([
        op(
          OutboxKind.requestCompletion,
          answer: 'a1',
          status: OutboxStatus.inFlight,
          attempts: 3,
          lastError: 'offline',
        ),
      ], isOnline: true);

      check(shown).isEmpty();
    });
  });
}
