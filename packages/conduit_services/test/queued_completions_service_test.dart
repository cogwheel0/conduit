@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show AnswerState, QueuedCompletionDisplay, QueuedCompletionPhase;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSettingsUnread;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Whether the connection is up, as the test sets it.
base class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

final class _ProxyAsks extends _Online {
  @override
  bool build() => false;
}

final _proxyAsks = NotifierProvider<_ProxyAsks, bool>(_ProxyAsks.new);

const _refusing = core.Model(
  id: 'refusing-model',
  name: 'Refusing',
  capabilities: <String, dynamic>{'reasoning_effort': false},
);

/// Advertises no reasoning effort: it is sent only the picker's.
const _plain = core.Model(id: 'plain-model', name: 'Plain');

/// Advertises reasoning effort: it is sent the chat's over the picker's.
const _reasoner = core.Model(id: 'gpt-5', name: 'GPT-5');

final class _Listed extends Models {
  @override
  Future<List<core.Model>> build() async => const [_refusing, _plain, _reasoner];
}

final class _NoneSelected extends SelectedModel {
  @override
  core.Model? build() => null;
}

/// Answers waiting in the outbox, as the daemon shows them: what each
/// shows on `chats.get`, and when a chat's queued answers change.
void main() {
  late AppDatabase db;
  late ProviderContainer container;
  late EventBus events;
  late List<EventEnvelope> seen;
  late StreamController<EventEnvelope> arrived;
  late QueuedCompletionsService queued;
  late TailscaleRouter router;
  // Signed out: no model holds a pick of its own.
  ApiService? api;

  setUp(() {
    api = null;
    // Settings read, inbuilt Tailscale off.
    router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
    db = AppDatabase(NativeDatabase.memory());
    PreferencesStore.debugReset();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        modelsProvider.overrideWith(_Listed.new),
        selectedModelProvider.overrideWith(_NoneSelected.new),
        apiServiceProvider.overrideWith((ref) => api),
        tailscaleRouterProvider.overrideWithValue(router),
        proxySignInNeededProvider.overrideWithBuild(
          (ref, _) => ref.watch(_proxyAsks) ? 'server' : null,
        ),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'server',
            name: 'Harbour',
            url: 'https://ai.internal.lan',
          ),
        ),
      ],
    );
    events = EventBus();
    seen = <EventEnvelope>[];
    arrived = StreamController<EventEnvelope>.broadcast();
    events.attach('w1', (event) {
      seen.add(event);
      arrived.add(event);
    });
    events.subscribe('w1', const EventSubscription());
    queued = QueuedCompletionsService(container, events);
  });

  tearDown(() async {
    await arrived.close();
    queued.dispose();
    container.dispose();
    await db.close();
    PreferencesStore.debugReset();
  });

  Future<int> enqueue(OutboxKind kind, {Map<String, dynamic>? payload}) =>
      db.transaction(
        () => db.outboxDao.enqueue(
          kind: kind,
          chatId: 'c1',
          payload: payload ?? const <String, dynamic>{},
        ),
      );

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  /// Runs [change], then waits until the chats are said to have changed for
  /// chat `c1`.
  Future<void> namedAfter(FutureOr<void> Function() change) async {
    final named = arrived.stream.firstWhere(
      (e) =>
          e.event == ConduitEvents.chatsChanged &&
          ChatsChanged.fromJson(e.payload).chatId == 'c1',
    );
    await change();
    await named;
  }

  List<String?> changedChats() => <String?>[
    for (final e in seen)
      if (e.event == ConduitEvents.chatsChanged)
        ChatsChanged.fromJson(e.payload).chatId,
  ];

  test('a chat read as its request changes says one thing of its answer: it '
      'waits, with Cancel, or it is being written', () async {
    final seq = await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    await settle();
    for (final (change, waits) in [
      (() => db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 0), true),
      (
        () => db.outboxDao.claimNextRunnable(
          nowEpochSeconds: 1 << 40,
          busyChatIds: const <String>{},
        ),
        false,
      ),
    ]) {
      // Read at once, before this service hears of the change.
      await change();
      final (queued: shown, :states) = await queued.forChat('c1');
      expect(shown.containsKey('a1'), waits);
      expect(states, {'a1': waits ? AnswerState.waiting : AnswerState.written});
    }
  });

  test(
    'an answer held up by its chat\'s update shows queued until it goes out',
    () async {
      final update = await enqueue(OutboxKind.updateChat);
      final completion = await enqueue(
        OutboxKind.requestCompletion,
        payload: const RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: 'gpt',
        ).toJson(),
      );
      await settle();
      // Not tried yet: nothing shows, as a send normally goes out at once.
      expect((await queued.forChat('c1')).queued, isEmpty);
      expect(queued.isQueued('c1', 'a1'), isFalse);

      // The chat's update could not go out: the server is out of reach.
      await db.outboxDao.markOfflineDeferred(update, nextAttemptAt: 0);
      await settle();
      expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
        'a1': const QueuedCompletionDto(offline: true),
      });
      expect(queued.isQueued('c1', 'a1'), isTrue);
      expect(changedChats(), contains('c1'));

      // Back online: the update goes, then the answer's request.
      await db.outboxDao.markDone(update);
      await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: 1 << 40,
        busyChatIds: const <String>{},
      );
      await settle();
      expect(queued.isQueued('c1', 'a1'), isFalse);
      expect(queued.wasQueued('c1', 'a1'), isTrue);
      expect(queued.hasQueued('c1'), isFalse);
      await db.outboxDao.markDone(completion);
    },
  );

  test('an answer waiting while the proxy asks for its sign-in says so, from '
      'then until the proxy lets the app through', () async {
    final proxy = container.read(_proxyAsks.notifier);
    Future<QueuedCompletionDto?> shown() async =>
        (await queued.forChat('c1')).queued['a1'];
    final completion = await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    await namedAfter(
      () => db.outboxDao.markOfflineDeferred(completion, nextAttemptAt: 0),
    );
    expect(await shown(), const QueuedCompletionDto(offline: true));

    await namedAfter(() => proxy.set(true));
    expect(await shown(), const QueuedCompletionDto(errorType: 'proxySignIn'));

    await namedAfter(() => proxy.set(false));
    expect(await shown(), const QueuedCompletionDto(offline: true));

    // One that stopped trying says that, with Retry.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a1',
          phase: QueuedCompletionPhase.failed,
          isOffline: false,
        ),
        proxyAsks: true,
      ),
      const QueuedCompletionDto(failed: true),
    );

    // Tailscale's refusal is said over the proxy, still without a connection.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a1',
          phase: QueuedCompletionPhase.pending,
          isOffline: true,
        ),
        alwaysRefused: 'off',
        proxyAsks: true,
      ),
      const QueuedCompletionDto(offline: true, alwaysRefused: 'off'),
    );
  });

  test('an answer waiting for its server set to Always while Tailscale is '
      'not connected says why, and its chat is named again when that '
      'changes', () async {
    // Another connection saved at the server's address is set to Always.
    router.setServerOverrides([
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ]);
    await container.read(activeServerProvider.future);
    // The answer waits, saying [reason] or none.
    Future<void> waits([String? reason]) async => expect(
      (await queued.forChat('c1')).queued,
      {'a1': QueuedCompletionDto(offline: true, alwaysRefused: reason)},
    );
    final completion = await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    await namedAfter(
      () => db.outboxDao.markOfflineDeferred(completion, nextAttemptAt: 0),
    );
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(offline: true, alwaysRefused: 'off'),
    });

    // Tailscale starting: not yet a refusal, so no reason, said again; it
    // needs a login after all: that is why, said again.
    await namedAfter(
      () => router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(state: TailscaleConnectionState.starting),
      ),
    );
    await waits();
    await namedAfter(
      () => router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      ),
    );
    await waits('needsLogin');

    // Tailscale connects: no reason, said again.
    await namedAfter(
      () => router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: 4180,
          proxyUsername: 'u',
          proxyTailnetUsername: 'u-tailnet',
          proxyPassword: 'p',
        ),
      ),
    );
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(offline: true),
    });

    // Off again, then the Always connection is set back to Automatic.
    await namedAfter(
      () => router.updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      ),
    );
    await waits('off');
    await namedAfter(
      () => router.setServerOverrides([
        (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.auto),
      ]),
    );
    await waits();
  });

  test('a refusal that repeats what the account sends is shown without it', () async {
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Harbour',
        url: 'https://ai.internal.lan',
        customHeaders: {'X-Gate': 'tide-gate-4711'},
      ),
      workerManager: WorkerManager(),
    );
    final request = await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    await db.outboxDao.markParked(
      request,
      error:
          'SyncTerminalException(400): Chat completion failed (400): '
          'Unknown gate tide-gate-4711 for this model',
    );
    await settle();
    final shown = (await queued.forChat('c1')).queued['a1']!.error;
    expect(shown, startsWith('Unknown gate '));
    expect(shown, isNot(contains('tide-gate-4711')));
    expect(shown, endsWith(' for this model'));
  });

  test('an answer behind its chat\'s update shows queued once the update waits '
      'for the connection', () async {
    final update = await enqueue(OutboxKind.updateChat);
    await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    // Tried once: a retry follows, and nothing shows for it.
    await db.outboxDao.markFailedRetryable(
      update,
      error: 'connection error',
      nextAttemptAt: 0,
    );
    await settle();
    expect((await queued.forChat('c1')).queued, isEmpty);

    // The connection goes: the outbox tries nothing more until it is back,
    // so the update waits for it, and the answer behind it shows waiting
    // (the phone's rule).
    container.read(_online.notifier).set(false);
    await settle();
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(offline: true),
    });
    expect(queued.isQueued('c1', 'a1'), isTrue);
    await db.outboxDao.markOfflineDeferred(update, nextAttemptAt: 0);
    await settle();
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(offline: true),
    });
    expect(queued.isQueued('c1', 'a1'), isTrue);

    // Back online, the outbox sends the update, and nothing waits.
    container.read(_online.notifier).set(true);
    await db.outboxDao.markDone(update);
    await settle();
    expect(queued.isQueued('c1', 'a1'), isFalse);
  });

  test('an answer says why when its settings could not be read: from the '
      'first try, while it waits for the next, and once it stopped', () async {
    final seq = await enqueue(
      OutboxKind.requestCompletion,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'gpt',
      ).toJson(),
    );
    final unread = const ChatSettingsUnread().toString();
    await db.outboxDao.markFailedRetryable(
      seq,
      error: unread,
      nextAttemptAt: 0,
    );
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(errorType: 'settingsUnread'),
    });
    // Without a connection that is what it waits for.
    container.read(_online.notifier).set(false);
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(offline: true),
    });
    container.read(_online.notifier).set(true);
    // The next try is under way.
    await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: 1,
      busyChatIds: const <String>{},
    );
    expect((await queued.forChat('c1')).queued, isEmpty);

    await db.outboxDao.markParked(seq, error: unread);
    expect((await queued.forChat('c1')).queued, <String, QueuedCompletionDto>{
      'a1': const QueuedCompletionDto(
        failed: true,
        errorType: 'settingsUnread',
      ),
    });
  });

  // Issue #779's recovery, as the phone's answer offers it: the error names
  // the parameter, and the request was sent an effort the model takes,
  // frozen in it or saved on the chat since.
  for (final (name, model, frozenChat, frozenPick, savedNow, offered)
      in <(String, core.Model, String?, String?, String?, bool)>[
        ('a model that refuses it', _refusing, 'high', 'high', null, false),
        ('a plain model, sent only the chat\'s', _plain, 'high', null, null,
            false),
        ('a plain model, sent its pick', _plain, null, 'high', null, true),
        ('an advertising model', _reasoner, 'high', null, null, true),
        ('a chat that saved one since', _reasoner, null, null, 'high', true),
        ('nothing frozen or saved', _reasoner, null, null, null, false),
      ]) {
    test('Retry Without Reasoning Effort for $name: $offered', () async {
      await container.read(modelsProvider.future);
      await db.into(db.chats).insert(
        ChatsCompanion.insert(
          id: 'c1',
          title: 'Ferns',
          createdAt: 1,
          updatedAt: 1,
          bodySynced: const Value(true),
          rawExtra: Value(
            jsonEncode(<String, dynamic>{
              'params': <String, dynamic>{'reasoning_effort': ?savedNow},
            }),
          ),
        ),
      );
      await db.into(db.messages).insert(
        MessagesCompanion.insert(
          id: 'a1',
          chatId: 'c1',
          role: 'assistant',
          content: '',
          model: Value(model.id),
          createdAt: 1,
          orderIndex: 1,
          payload: '{}',
        ),
      );
      final seq = await enqueue(
        OutboxKind.requestCompletion,
        payload: RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: model.id,
          chatSettings: OpenWebUiChatSettingsSnapshot(
            params: <String, dynamic>{'reasoning_effort': ?frozenChat},
            reasoningEffort: frozenPick,
          ),
        ).toJson(),
      );
      await db.outboxDao.markParked(
        seq,
        error: 'Upstream rejected reasoning_effort',
      );
      await settle();

      final shown = (await queued.forChat('c1')).queued;
      expect(shown['a1']?.failed, isTrue);
      expect(shown['a1']?.reasoningEffortRejected, offered);
    });
  }
}
