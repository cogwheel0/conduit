import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show openWebUiNotReached;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase asked;
  late AppDatabase next;
  late AppDatabase direct;
  late _ShareApi api;
  late ProviderContainer container;
  late bool warned;

  final session = NotifierProvider<_Held<Object>, Object?>(
    () => _Held(Object()),
  );
  final client = NotifierProvider<_Held<_ShareApi>, _ShareApi?>(
    () => _Held(api),
  );
  // Null when it cannot open.
  final database = NotifierProvider<_Held<AppDatabase>, AppDatabase?>(
    () => _Held(asked),
  );

  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() {
    asked = AppDatabase(NativeDatabase.memory());
    next = AppDatabase(NativeDatabase.memory());
    direct = AppDatabase(NativeDatabase.memory());
    api = _ShareApi();
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        ...openWebUiStorageOpenOverrides().take(1),
        appDatabaseProvider.overrideWith(
          (ref) =>
              ref.watch(database) ?? (throw StateError('database is damaged')),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(session)!,
        ),
        directLocalDatabaseProvider.overrideWithValue(direct),
        isAuthenticatedProvider2.overrideWithValue(true),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        reviewerModeProvider.overrideWithValue(false),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        apiServiceProvider.overrideWith((ref) => ref.watch(client)),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
      ],
    );
    for (final db in [asked, next, direct]) {
      addTearDown(db.close);
    }
    addTearDown(api.dispose);
    addTearDown(container.dispose);
  });

  final id = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.openWebUi,
  ).scopedId;

  Future<void> store(AppDatabase db, String? link) =>
      db.chatsDao.upsertServerChat(
        rows: const ChatRows(
          chat: ChatRowData(
            id: 'chat-kite',
            title: 'Kite festival',
            createdAt: 1766300000,
            updatedAt: 1766300000,
          ),
          blobHadTitle: true,
          blobHadHistory: false,
        ),
        shareId: link,
      );
  Future<String?> stored(AppDatabase db) async =>
      (await db.chatsDao.getChat('chat-kite'))!.shareId;
  Future<String?> listed() async =>
      (await container.read(conversationsProvider.future)).single.shareId;

  for (final answer in [null, '']) {
    test('a share answered with ${answer == null ? 'no' : 'an empty'} link '
        'fails, and the link known stays', () async {
      await store(asked, 'share-old');
      container.listen(conversationsProvider, (_, _) {});
      expect(await listed(), 'share-old');
      api.answer = answer;

      await expectLater(
        shareConversationLink(container, id),
        throwsA(isA<StateError>()),
      );

      expect(await stored(asked), 'share-old');
      expect(await listed(), 'share-old');
    });
  }

  test('a share that must ask what link there is says that the server was not '
      'reached', () async {
    await store(asked, null);
    final port = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final away = _ShareApi('http://127.0.0.1:${port.port}')
      ..asksServer = true
      ..updateAuthToken('synthetic-token');
    await port.close();
    addTearDown(away.dispose);
    final notReached = throwsA(
      predicate<Object>(openWebUiNotReached, 'not reached'),
    );

    await container.read(activeServerProvider.future);
    for (final api in [away, null]) {
      container.read(client.notifier).put(api);
      await expectLater(
        shareConversationLink(container, id, unconfirmedShareId: ''),
        notReached,
      );
    }
    expect(away.sent, isEmpty);
  });

  test('a link published through a rebuilt client has its address', () async {
    await store(asked, null);
    final rebuilt = _ShareApi('https://kite-lan.example.test');
    addTearDown(rebuilt.dispose);
    final busy = Completer<void>();
    final save = container
        .read(chatLocksProvider)
        .runExclusive('chat-kite', () => busy.future);

    final sharing = shareConversationLink(container, id);
    container.read(client.notifier).put(rebuilt);
    busy.complete();
    await save;

    expect((await sharing).url, 'https://kite-lan.example.test/s/share-kite');
    expect(rebuilt.sent, ['share']);
  });

  test('a link made elsewhere is not handed out at an address no longer in '
      'use', () async {
    await store(asked, null);
    final rebuilt = _ShareApi('https://kite-lan.example.test');
    addTearDown(rebuilt.dispose);
    final held = api.held = Completer<void>();

    final refused = expectLater(
      shareConversationLink(container, id, unconfirmedShareId: ''),
      throwsA(isA<OpenWebUiConversationOwnershipException>()),
    );
    await api.asked.future;
    container.read(client.notifier).put(rebuilt);
    held.complete();
    await refused;

    expect(rebuilt.sent, isEmpty);
  });

  for (final (label, link, change) in [
    (
      'share',
      'share-kite',
      () async => (await shareConversation(container, id)).shareId,
    ),
    (
      'delete',
      null,
      () => deleteConversationShareLink(container, id).then((_) => null),
    ),
  ]) {
    final before = link == null ? 'share-old' : null;

    test('a refused $label leaves the link known', () async {
      await store(asked, before);
      api.refused = StateError('refused');

      await expectLater(change(), throwsA(same(api.refused)));

      expect(await stored(asked), before);
    });

    test('a $label goes to the server though the database cannot '
        'open', () async {
      container.read(database.notifier).put(null);

      expect(await change(), link);

      expect(api.sent, [label]);
    });

    test('a $label answered once another session took over the same database '
        'is neither stored nor listed', () async {
      await store(asked, before);
      container.listen(conversationsProvider, (_, _) {});
      expect(await listed(), before);
      final held = api.held = Completer<void>();

      final changing = change();
      await api.asked.future;
      container.read(session.notifier).put(Object());
      held.complete();

      expect(await changing, link);
      expect(await stored(asked), before);
      expect(await listed(), before);
    });

    test('a $label answered once another account is in use is stored with the '
        'account that asked', () async {
      await store(asked, before);
      await store(next, before);
      final held = api.held = Completer<void>();

      final changing = change();
      await api.asked.future;
      container.read(session.notifier).put(Object());
      container.read(database.notifier).put(next);
      held.complete();

      expect(await changing, link);
      expect(await stored(asked), link);
      expect(await stored(next), before);
      expect(await listed(), before);
    });

    test('a $label answered once the next account\'s database failed to open '
        'is stored with the account that asked', () async {
      await store(asked, before);
      final held = api.held = Completer<void>();

      final changing = change();
      await api.asked.future;
      container.read(session.notifier).put(Object());
      container.read(database.notifier).put(null);
      held.complete();

      expect(await changing, link);
      expect(await stored(asked), link);
    });

    test('a $label answered once the session\'s client was rebuilt is stored '
        'and listed', () async {
      await store(asked, before);
      container.listen(conversationsProvider, (_, _) {});
      expect(await listed(), before);
      final held = api.held = Completer<void>();
      final rebuilt = _ShareApi();
      addTearDown(rebuilt.dispose);

      final changing = change();
      await api.asked.future;
      container.read(client.notifier).put(rebuilt);
      held.complete();

      expect(await changing, link);
      expect(rebuilt.sent, isEmpty);
      expect(await stored(asked), link);
      expect(await listed(), link);
    });

    for (final gone in [false, true]) {
      test(
        'a $label that waited for the chat while the session\'s client was '
        '${gone ? 'lost is not sent' : 'rebuilt goes through the new one'}',
        () async {
          await store(asked, before);
          final rebuilt = _ShareApi();
          addTearDown(rebuilt.dispose);
          final busy = Completer<void>();
          final save = container
              .read(chatLocksProvider)
              .runExclusive('chat-kite', () => busy.future);

          final changing = change();
          final settled = gone
              ? expectLater(changing, throwsA(isA<Exception>()))
              : expectLater(changing, completion(link));
          container.read(client.notifier).put(gone ? null : rebuilt);
          busy.complete();
          await save;
          await settled;

          expect(api.sent, isEmpty);
          expect(rebuilt.sent, gone ? isEmpty : [label]);
          expect(await stored(asked), gone ? before : link);
        },
      );
    }

    test('a $label that waited for the chat while the session changed is not '
        'sent', () async {
      await store(asked, before);
      final busy = Completer<void>();
      final save = container
          .read(chatLocksProvider)
          .runExclusive('chat-kite', () => busy.future);

      final refused = expectLater(
        change(),
        throwsA(isA<OpenWebUiAccountChangedException>()),
      );
      container.read(session.notifier).put(Object());
      busy.complete();
      await save;
      await refused;

      expect(api.sent, isEmpty);
      expect(await stored(asked), before);
    });
  }
}

final class _Held<T> extends Notifier<T?> {
  _Held(this._first);

  final T? _first;

  @override
  T? build() => _first;

  void put(T? value) => state = value;
}

final class _ShareApi extends ApiService {
  _ShareApi([String url = 'https://kite.example.test'])
    : super(
        serverConfig: ServerConfig(
          id: 'server-kite',
          name: 'Kite server',
          url: url,
        ),
        workerManager: WorkerManager(),
      );

  String? answer = 'share-kite';

  /// Whether the look for a link goes to the server's address.
  bool asksServer = false;
  Object? refused;
  final sent = <String>[];

  final asked = Completer<void>();
  Completer<void>? held;

  Future<void> _ask(String what) async {
    sent.add(what);
    if (!asked.isCompleted) asked.complete();
    if (refused case final error?) throw error;
    await held?.future;
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (asksServer) return super.getChatRaw(id, authSnapshot: authSnapshot);
    await _ask('look up');
    return {'id': id, 'share_id': answer};
  }

  @override
  Future<String?> shareConversation(String id) async {
    await _ask('share');
    return answer;
  }

  @override
  Future<void> deleteSharedConversation(String id) => _ask('delete');
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}
