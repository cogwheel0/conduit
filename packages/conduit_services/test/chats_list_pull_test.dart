@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart'
    show
        appDatabaseProvider,
        databaseManagerProvider,
        directLocalDatabaseProvider;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart'
    show libreChatAwaitingApprovalProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show
        activeLibreChatAccountProvider,
        libreChatCapabilitiesProvider,
        libreChatDatabaseProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatActiveGenerationsProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider, PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/sync/chat_list_failed.dart';
import 'package:conduit_core/sync/chat_list_known.dart';
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        Value,
        driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/chats_service_fakes.dart';

/// Fails every read mark's write, as a full disk would.
final class _FailingReadMarks extends QueryInterceptor {
  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('last_read_at')) {
      throw StateError('database or disk is full');
    }
    return executor.runUpdate(statement, args);
  }
}

/// The account's sync, recording each pull by its reason and each check for
/// chats deleted elsewhere.
final class _Sync implements PrimarySync {
  _Sync({this.canSync = true});

  @override
  final bool canSync;

  final pulls = <String>[];
  var reconciles = 0;

  /// What each pull reports.
  PullResult? result;
  Completer<PullResult>? pending;

  /// Told of each result, as the accounts' own syncs tell theirs.
  void Function(PullResult result)? onPulled;
  Completer<void>? reconciling;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    pulls.add(reason);
    if (pending case final wait?) return wait.future;
    if (result case final result?) onPulled?.call(result);
    return result;
  }

  /// A refusal the reconcile meets: as the real one does, it is noted for
  /// the call and swallowed.
  TailscaleRouteRefused? refusing;

  @override
  Future<void> reconcileNow() async {
    reconciles++;
    await reconciling?.future;
    if (refusing case final refusal?) witnessed(refusal);
  }

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

Conversation _listed(String id, ChatStorageKind storage) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: id,
        createdAt: DateTime.utc(2026, 11, 1),
        updatedAt: DateTime.utc(2026, 11, 2),
      ),
      storage,
    );

void main() {
  late PullCountingEngine engine;
  late ProviderContainer container;
  late DateTime now;
  late ChatsService chats;

  setUp(() {
    engine = PullCountingEngine();
    container = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    now = DateTime(2026, 11, 9, 12);
    chats = ChatsService(container, now: () => now);
  });

  tearDown(() => container.dispose());

  Future<void> list() async {
    await chats.list();
    // The pull runs in the background.
    await pumpEventQueue();
  }

  test('a list soon after a successful pull does not pull again', () async {
    engine.reachable = true;
    await list();
    now = now.add(const Duration(seconds: 5));
    await list();
    expect(engine.pulls, 1);

    now = now.add(const Duration(seconds: 30));
    await list();
    expect(engine.pulls, 2);
  });

  test('a list after a failed pull pulls again, so the server coming back '
      'is caught up at once', () async {
    // Launched with the server out of reach.
    await list();
    expect(engine.pulls, 1);

    // It is back; the window lists again a few seconds later.
    engine.reachable = true;
    now = now.add(const Duration(seconds: 5));
    await list();
    expect(engine.pulls, 2);

    // That one succeeded: the floor holds again.
    now = now.add(const Duration(seconds: 5));
    await list();
    expect(engine.pulls, 2);
  });

  group('with LibreChat in charge', () {
    late _Sync sync;
    late ProviderContainer scoped;
    late ChatsService service;
    late PrimaryAccountRef account;

    setUp(() {
      account = const PrimaryAccountRef(PrimaryAccountKind.libreChat, 'one');
      sync = _Sync();
      scoped = ProviderContainer(
        overrides: [
          primaryAccountProvider.overrideWith((_) => account),
          syncEngineProvider.overrideWith(() => engine),
          primarySyncProvider.overrideWithValue(sync),
          accountChatListReadProvider.overrideWithValue(true),
          conversationsProvider.overrideWith(ListedConversations.new),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(scoped.dispose);
      sync.onPulled = scoped
          .read(chatListPullEndProvider.notifier)
          .libreChatPulled;
      service = ChatsService(scoped, now: () => now);
    });

    Future<void> listLibreChat() async {
      await service.list();
      await pumpEventQueue();
    }

    test('has the list read again once the account\'s rights are known, not '
        'each time they cannot be read', () {
      fakeAsync((async) {
        var away = true;
        var reads = 0;
        final container = ProviderContainer(
          parent: scoped,
          retry: daemonProviderRetry,
          overrides: [
            libreChatCapabilitiesProvider.overrideWith((ref) async {
              reads++;
              if (away) throw const SocketException('No route to host');
              return LibreChatCapabilities.minimal;
            }),
          ],
        );
        final events = EventBus();
        var said = 0;
        events.attach('window', (e) {
          if (e.event == ConduitEvents.chatsChanged) said++;
        });
        ChatsService(container, events: events);
        // The list itself, as it is first there.
        async.elapse(const Duration(seconds: 1));
        said = 0;
        async.elapse(const Duration(seconds: 20));
        check(reads).isGreaterThan(5);
        check(said).equals(0);
        away = false;
        async.elapse(const Duration(seconds: 20));
        check(said).equals(1);

        // Known once, they are read again: not to be had, then as before.
        final before = reads;
        away = true;
        container.invalidate(libreChatCapabilitiesProvider);
        async.elapse(const Duration(seconds: 20));
        away = false;
        async.elapse(const Duration(seconds: 20));
        check(reads).isGreaterThan(before + 1);
        check(said).equals(1);
        container.dispose();
        async.flushMicrotasks();
      });
    });

    for (final inFlight in [false, true]) {
      test(
        'another account gets its own first pull (pending: $inFlight)',
        () async {
          final first = inFlight ? Completer<PullResult>() : null;
          sync.pending = first;
          await listLibreChat();
          account = const PrimaryAccountRef(
            PrimaryAccountKind.libreChat,
            'two',
          );
          scoped.invalidate(primaryAccountProvider);
          sync.pending = null;
          await listLibreChat();
          expect(sync.pulls, ['chats.list', 'chats.list']);
          first?.complete(
            const PullResult(success: false, watermarkAdvanced: false),
          );
          await pumpEventQueue();
          now = now.add(const Duration(seconds: 5));
          await listLibreChat();
          expect(sync.pulls, ['chats.list', 'chats.list']);
        },
      );
    }

    test('a list after its failed pull pulls again, whatever Open WebUI\'s '
        'last pull did', () async {
      engine.reachable = true;
      sync.result = const PullResult(success: false, watermarkAdvanced: false);
      await listLibreChat();

      sync.result = const PullResult(success: true, watermarkAdvanced: true);
      now = now.add(const Duration(seconds: 5));
      await listLibreChat();
      expect(sync.pulls, ['chats.list', 'chats.list']);

      now = now.add(const Duration(seconds: 5));
      await listLibreChat();
      expect(sync.pulls, hasLength(2));
    });

    test('a failed pull holds the list that follows at once, as the one its '
        'own announcement prompts, and lets a later one through', () async {
      sync.result = const PullResult(
        success: false,
        changedChats: 2,
        failedFetches: 1,
        watermarkAdvanced: false,
      );
      await listLibreChat();

      now = now.add(const Duration(seconds: 1));
      await listLibreChat();
      expect(sync.pulls, ['chats.list']);

      now = now.add(const Duration(seconds: 3));
      await listLibreChat();
      expect(sync.pulls, ['chats.list', 'chats.list']);
    });

    test('a list soon after its successful pull does not pull again, though '
        'Open WebUI\'s last pull failed', () async {
      scoped.read(syncEngineProvider);
      engine.failed();
      sync.result = const PullResult(success: true, watermarkAdvanced: true);
      await listLibreChat();

      now = now.add(const Duration(seconds: 5));
      await listLibreChat();
      expect(sync.pulls, ['chats.list']);
    });

    test('a refresh somebody asks for always pulls, and says how it went', () async {
      sync.result = const PullResult(success: true, watermarkAdvanced: true);
      await listLibreChat();
      now = now.add(const Duration(seconds: 5));
      await listLibreChat();
      check(sync.pulls).deepEquals(['chats.list']);

      sync.result = const PullResult(
        success: false,
        listFailed: true,
        watermarkAdvanced: false,
      );
      await service.refresh();
      check(sync.pulls).deepEquals(['chats.list', 'refresh']);
      check(service.syncState().lastError)
          .equals(ConduitErrorCodes.connectionFailed);

      // The list it announces asks for no pull of its own.
      await listLibreChat();
      check(sync.pulls).length.equals(2);
      sync.result = const PullResult(success: true, watermarkAdvanced: true);
      await service.refresh();
      now = now.add(const Duration(seconds: 5));
      await listLibreChat();
      check(sync.pulls).length.equals(3);
      check(service.syncState().lastError).isNull();
    });

    test('a list that could not be read is said, and that it was read since; '
        'not single chats that were missed', () async {
      final events = EventBus();
      final said = <String?>[];
      events.attach('window', (e) {
        if (e.event == ConduitEvents.syncStatus) {
          said.add(SyncState.fromJson(e.payload).lastError);
        }
      });
      service = ChatsService(scoped, events: events, now: () => now);
      Future<void> pulls({
        required bool success,
        int missed = 0,
        bool? listFailed,
      }) async {
        sync.result = PullResult(
          success: success,
          failedFetches: missed,
          listFailed: listFailed ?? (!success && missed == 0),
          watermarkAdvanced: success,
        );
        now = now.add(const Duration(minutes: 1));
        await listLibreChat();
      }

      const failed = ConduitErrorCodes.connectionFailed;
      await pulls(success: true);
      await pulls(success: false, missed: 1);
      check(said).isEmpty();
      await pulls(success: false);
      await pulls(success: false);
      check(said).deepEquals([failed]);
      check(service.syncState().lastError).equals(failed);
      await pulls(success: true);
      check(said).deepEquals([failed, null]);

      // Both at once; then read by a pull no window asked for.
      await pulls(success: false, missed: 1, listFailed: true);
      check(said).deepEquals([failed, null, failed]);
      sync.result = const PullResult(success: true, watermarkAdvanced: true);
      await sync.requestPull(reason: 'notes-refresh');
      await pumpEventQueue();
      check(said).deepEquals([failed, null, failed, null]);

      // Of one account, it is no word on the next.
      await pulls(success: false);
      account = const PrimaryAccountRef(PrimaryAccountKind.libreChat, 'two');
      scoped.invalidate(primaryAccountProvider);
      check(service.syncState().lastError).isNull();
    });
  });

  for (final kind in PrimaryAccountKind.values) {
    test('the first sync of ${kind.name} is told once its list was read, though '
        'no pull has ended since the start', () async {
      var read = false;
      final scoped = ProviderContainer(
        parent: container,
        overrides: [
          primaryAccountKindProvider.overrideWithValue(kind),
          accountChatListReadProvider.overrideWith((ref) => read),
        ],
      );
      addTearDown(scoped.dispose);
      final events = EventBus();
      final said = Completer<bool>();
      events.attach('window', (e) {
        if (e.event == ConduitEvents.syncStatus) {
          said.complete(SyncState.fromJson(e.payload).everCompleted);
        }
      });
      final service = ChatsService(scoped, events: events, now: () => now);
      check(service.syncState().everCompleted).isFalse();
      read = true;
      scoped.invalidate(accountChatListReadProvider);
      check(await said.future).isTrue();
    });
  }

  group('chats.refresh', () {
    ProviderContainer refreshing(_Sync sync) {
      final scoped = ProviderContainer(
        overrides: [
          syncEngineProvider.overrideWith(() => engine),
          primarySyncProvider.overrideWithValue(sync),
          conversationsProvider.overrideWith(ListedConversations.new),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(scoped.dispose);
      return scoped;
    }

    test('pulls and removes chats deleted elsewhere each time, however '
        'recently it last did, as pull to refresh does', () async {
      final sync = _Sync();
      final service = ChatsService(refreshing(sync), now: () => now);

      await service.refresh();
      await service.refresh();

      expect(sync.pulls.where((reason) => reason == 'refresh'), hasLength(2));
      expect(sync.reconciles, 2);
      // The list each refresh answers with is as fresh as it gets: it asks
      // for no pull of its own.
      expect(sync.pulls.where((reason) => reason == 'chats.list'), isEmpty);

      // And it leaves the lists' own throttle alone where it isn't known
      // whether it reached its server: the next list still pulls.
      await service.list();
      expect(
        sync.pulls.where((reason) => reason == 'chats.list'),
        hasLength(1),
      );
    });

    test('holds the pull of a list its own chats have asked for while it '
        'still looks for deleted ones', () async {
      final sync = _Sync()
        ..result = const PullResult(success: true, watermarkAdvanced: true);
      final service = ChatsService(refreshing(sync), now: () => now);
      await service.list();
      await pumpEventQueue();
      now = now.add(const Duration(minutes: 1));

      final deleted = sync.reconciling = Completer<void>();
      final refreshed = service.refresh();
      await pumpEventQueue();
      await service.list();
      await pumpEventQueue();
      check(sync.pulls).deepEquals(['chats.list', 'refresh']);
      deleted.complete();
      await refreshed;
    });

    test('says a refusal of a server set to Always the pull swallowed, for '
        'the screen to say why over what it shows', () async {
      final sync = _Sync()
        ..refusing = const TailscaleRouteRefused(
          TailscaleRefusalReason.off,
          always: true,
        );
      final service = ChatsService(refreshing(sync), now: () => now);

      await check(service.refresh()).throws<TailscaleRouteRefused>();

      sync.refusing = const TailscaleRouteRefused(TailscaleRefusalReason.off);
      await service.refresh();
    });

    test('says the refusal when its pull joined one started elsewhere: its '
        'own reconcile met it', () async {
      // The joined pull's requests were made, and refused, outside this
      // refresh; the reconcile after it is this refresh's own.
      final pulled = Completer<PullResult>();
      final sync = _Sync()
        ..pending = pulled
        ..refusing = const TailscaleRouteRefused(
          TailscaleRefusalReason.off,
          always: true,
        );
      final service = ChatsService(refreshing(sync), now: () => now);

      final refreshed = service.refresh();
      pulled.complete(
        const PullResult(success: false, watermarkAdvanced: false),
      );

      await check(refreshed).throws<TailscaleRouteRefused>();
    });

    test('with no account to sync, pulls nothing and answers the list as '
        'this device has it', () async {
      final sync = _Sync(canSync: false);
      final service = ChatsService(refreshing(sync), now: () => now);

      final listed = await service.refresh();

      expect(sync.pulls.where((reason) => reason == 'refresh'), isEmpty);
      expect(sync.reconciles, 0);
      expect(listed.chats, isEmpty);
    });
  });

  group('chats.loadMoreArchived', () {
    test('pages archived chats in once they are included, and says how many '
        'there are in all', () async {
      final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
      );
      final db = AppDatabase(NativeDatabase.memory());
      final direct = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(direct.close);
      await db.transaction(() async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'active',
          title: 'Active',
          createdAt: 1000,
          updatedAt: 1000,
        );
        for (var i = 0; i < 450; i++) {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'archived-$i',
            title: 'Archived $i',
            createdAt: i,
            updatedAt: i,
            archived: true,
          );
        }
      });
      final scoped = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          directLocalDatabaseProvider.overrideWithValue(direct),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
          syncEngineProvider.overrideWith(() => engine),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(scoped.dispose);
      final service = ChatsService(scoped, now: () => now);
      int archived(ChatList list) =>
          list.chats.where((chat) => chat.archived && !chat.pinned).length;

      // Not included yet: nothing to page.
      final before = await service.loadMoreArchived();
      expect((archived(before), before.archivedVisible), (0, false));

      final first = await service.setArchivedVisible(visible: true);
      expect((archived(first), first.archivedCount), (200, 450));

      final second = await service.loadMoreArchived();
      expect(archived(second), 400);

      final last = await service.loadMoreArchived();
      expect(archived(last), 450);
      expect(archived(last), last.archivedCount);
      expect(last.chats.where((chat) => !chat.archived), hasLength(1));
    });
  });

  group('a listed chat\'s state', () {
    ProviderContainer listing(List<Conversation> chats) {
      final scoped = ProviderContainer(
        overrides: [
          syncEngineProvider.overrideWith(() => engine),
          conversationsProvider.overrideWith(() => ListedConversations(chats)),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
          activeLibreChatAccountProvider.overrideWithValue(null),
        ],
      );
      addTearDown(scoped.dispose);
      return scoped;
    }

    String onDevice(String id) =>
        ChatStorageIdentity(rawId: id, storage: ChatStorageKind.directLocal)
            .scopedId;

    test('an answer the app writes, which the turns here never see, shows '
        'the chat answering and not unread, whichever backend writes '
        'it', () async {
      final scoped = listing([
        _listed('chat-a', ChatStorageKind.openWebUi),
        _listed('chat-b', ChatStorageKind.libreChat),
        _listed('chat-c', ChatStorageKind.directLocal),
        _listed('chat-d', ChatStorageKind.directLocal),
      ]);
      // As the socket reports a chat a server holds: by its raw id.
      scoped.read(activeChatIdsProvider.notifier).setActive('chat-a');
      scoped.read(libreChatActiveGenerationsProvider.notifier).add('chat-b');
      holdAnsweringChat(scoped, onDevice('chat-c'));

      final chats = (await ChatsService(scoped).list()).chats;

      expect(chats.map((chat) => (chat.id, chat.answering, chat.unread)), [
        ('chat-a', true, false),
        ('chat-b', true, false),
        ('chat-c', true, false),
        ('chat-d', false, true),
      ]);
    });

    test('a chat waiting for an approval says so', () async {
      final scoped = listing([
        _listed('chat-a', ChatStorageKind.openWebUi),
        _listed('chat-b', ChatStorageKind.openWebUi),
        _listed('chat-c', ChatStorageKind.libreChat),
      ]);
      scoped
          .read(pendingApprovalChatIdsProvider.notifier)
          .set('chat-b', pending: true);
      // A LibreChat reply this app runs, paused on a tool approval.
      scoped.read(libreChatAwaitingApprovalProvider.notifier).publish([
        (accountId: null, conversationId: 'chat-c'),
      ]);

      final chats = (await ChatsService(scoped).list()).chats;

      expect(chats.map((chat) => (chat.id, chat.awaitingApproval)), [
        ('chat-a', false),
        ('chat-b', true),
        ('chat-c', true),
      ]);
    });

    test('a chat kept on this device is marked so, and is not one the '
        'socket names by the same raw id', () async {
      final scoped = listing([
        _listed('chat-a', ChatStorageKind.directLocal),
        _listed('chat-b', ChatStorageKind.libreChat),
      ]);
      scoped.read(activeChatIdsProvider.notifier).setActive('chat-a');

      final chats = (await ChatsService(scoped).list()).chats;

      expect(chats.map((chat) => (chat.id, chat.onDevice, chat.answering)), [
        ('chat-a', true, false),
        ('chat-b', false, false),
      ]);
    });

    test('chats.changed is announced again when a chat starts or stops '
        'answering, or waiting for an approval', () {
      fakeAsync((time) {
        final scoped = listing(const <Conversation>[]);
        final events = EventBus();
        final announced = <String>[];
        events.attach('window', (envelope) => announced.add(envelope.event));
        ChatsService(scoped, events: events);
        scoped.read(conversationsProvider);
        time.elapse(const Duration(seconds: 1));
        announced.clear();

        scoped.read(activeChatIdsProvider.notifier).setActive('chat-a');
        time.elapse(const Duration(milliseconds: 250));
        expect(announced, [ConduitEvents.chatsChanged]);

        scoped
            .read(pendingApprovalChatIdsProvider.notifier)
            .set('chat-a', pending: true);
        time.elapse(const Duration(milliseconds: 250));
        scoped.read(activeChatIdsProvider.notifier).setInactive('chat-a');
        time.elapse(const Duration(milliseconds: 250));
        expect(announced, List.filled(3, ConduitEvents.chatsChanged));

        // A turn this app runs, in a chat kept on this device.
        final hold = holdAnsweringChat(scoped, onDevice('chat-b'));
        time.elapse(const Duration(milliseconds: 250));
        hold.release();
        time.elapse(const Duration(milliseconds: 250));
        expect(announced, List.filled(5, ConduitEvents.chatsChanged));
      });
    });
  });

  test('a read that could not be stored is answered as a failure, which a '
      'quitting window logs', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final failing = AppDatabase(
      NativeDatabase.memory().interceptWith(_FailingReadMarks()),
    );
    addTearDown(failing.close);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        appDatabaseProvider.overrideWith((ref) => failing),
      ],
    );
    addTearDown(scoped.dispose);

    await expectLater(
      ChatsService(scoped)
          .markUnread(const MarkUnread(chatId: 'chat-a', unread: false)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.serverError,
        ),
      ),
    );
  });

  test('a LibreChat chat not listed yet is pinned and archived in LibreChat', () async {
    // LibreChat is in charge; Open WebUI's account is still signed in
    // behind it.
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final libreChat = AppDatabase(NativeDatabase.memory());
    addTearDown(libreChat.close);
    final direct = AppDatabase(NativeDatabase.memory());
    addTearDown(direct.close);
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        libreChatDatabaseProvider.overrideWithValue(libreChat),
        directLocalDatabaseProvider.overrideWithValue(direct),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    // A copy just made: in LibreChat's store, not in the list yet.
    await libreChat.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'lc-copy',
        blob: <String, dynamic>{
          'title': 'Seed swap (copy)',
          'history': <String, dynamic>{
            'messages': <String, dynamic>{},
            'currentId': null,
          },
        },
        title: 'Seed swap (copy)',
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    final service = ChatsService(scoped, now: () => now);

    await service.setPinned('lc-copy', value: true);
    await service.setArchived('lc-copy', value: true);

    expect(owui.toggles, isEmpty, reason: 'sent to Open WebUI');
    final row = await libreChat.chatsDao.getChat('lc-copy');
    expect(row?.pinned, isTrue);
    expect(row?.archived, isTrue);
  });

  group('Mark All as Read', () {
    late AppDatabase libreChat;
    late AppDatabase openWebUi;
    late AppDatabase direct;
    late NotingOwuiApi owui;

    Future<void> seed(AppDatabase database, String id) =>
        database.chatsDao.upsertServerChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: id,
            blob: <String, dynamic>{
              'title': id,
              'history': <String, dynamic>{
                'messages': <String, dynamic>{},
                'currentId': null,
              },
            },
            title: id,
            createdAt: 1,
            updatedAt: 50,
          ),
        );

    Future<int?> readAt(AppDatabase database, String id) async =>
        (await database.chatsDao.getChat(id))!.lastReadAt;

    ChatsService service(PrimaryAccountKind primary) {
      final container = ProviderContainer(
        overrides: [
          syncEngineProvider.overrideWith(() => engine),
          conversationsProvider.overrideWith(ListedConversations.new),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'me',
              username: 'me',
              email: 'me@example.test',
              role: 'user',
            ),
          ),
          primaryAccountKindProvider.overrideWithValue(primary),
          libreChatDatabaseProvider.overrideWithValue(libreChat),
          appDatabaseProvider.overrideWithValue(openWebUi),
          directLocalDatabaseProvider.overrideWithValue(direct),
          apiServiceProvider.overrideWithValue(owui),
        ],
      );
      addTearDown(container.dispose);
      return ChatsService(container, now: () => now);
    }

    setUp(() async {
      final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
      );
      libreChat = AppDatabase(NativeDatabase.memory());
      openWebUi = AppDatabase(NativeDatabase.memory());
      direct = AppDatabase(NativeDatabase.memory());
      for (final db in [libreChat, openWebUi, direct]) {
        addTearDown(db.close);
        await seed(db, 'chat');
      }
      owui = NotingOwuiApi();
      addTearDown(owui.dispose);
    });

    test('a refused one is answered as a failure, with nothing marked '
        'here', () async {
      owui.markAllRefused = StateError('refused');
      final chats = service(PrimaryAccountKind.openWebUi);

      await check(chats.markAllRead()).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.serverError),
      );
      check(owui.toggles).deepEquals(['mark all read']);
      check(await readAt(openWebUi, 'chat')).isNull();
    });

    test('a failure that may pass if asked again says so; a refusal does '
        'not', () async {
      final chats = service(PrimaryAccountKind.openWebUi);
      Future<bool> retryable(Object failure) async {
        owui.markAllRefused = failure;
        try {
          await chats.markAllRead();
        } on RpcError catch (e) {
          return e.retryable;
        }
        fail('not refused');
      }

      DioException failed(DioExceptionType type, [int? status]) =>
          DioException(
            requestOptions: RequestOptions(path: '/api/v1/chats/read'),
            type: type,
            response: status == null
                ? null
                : Response(
                    requestOptions: RequestOptions(path: '/api/v1/chats/read'),
                    statusCode: status,
                  ),
          );
      check(await retryable(failed(DioExceptionType.connectionError))).isTrue();
      check(await retryable(failed(DioExceptionType.receiveTimeout))).isTrue();
      check(await retryable(failed(DioExceptionType.badResponse, 502))).isTrue();
      check(await retryable(failed(DioExceptionType.badResponse, 404))).isFalse();
      check(await retryable(StateError('no database'))).isFalse();
      check(await readAt(openWebUi, 'chat')).isNull();
    });

    // The Mac's and the iPhone page's pin and archive reach Open WebUI's
    // server and store only the flag, as the server keeps the chat's date:
    // a read chat stays read. A chat on the device takes the core's own
    // (envelope_changes_keep_read_test).
    test('a pin or archive made here and undone keeps a read Open WebUI chat '
        'read', () async {
      await openWebUi.chatsDao.setLastReadAt('chat', 50);
      final chats = service(PrimaryAccountKind.openWebUi);

      await chats.setPinned('chat', value: true);
      await chats.setPinned('chat', value: false);
      await chats.setArchived('chat', value: true);
      await chats.setArchived('chat', value: false);

      check(owui.toggles).deepEquals([
        'pin chat',
        'pin chat',
        'archive chat',
        'archive chat',
      ]);
      final row = (await openWebUi.chatsDao.getChat('chat'))!;
      check(row.updatedAt).equals(50);
      check(row.lastReadAt).equals(50);
    });

    // Which store each account's command reads is the core's
    // (chat_conversation_mutations_test); here, what the list offers.
    test('the list offers it for an Open WebUI or a LibreChat account', () async {
      final owuiList = await service(PrimaryAccountKind.openWebUi).list();
      final libreChatList = await service(PrimaryAccountKind.libreChat).list();

      check(owuiList.markAllRead).isTrue();
      check(libreChatList.markAllRead).isTrue();
    });
  });

  group('a chat named by an id scoped to its store, with both stores '
      'holding its raw id', () {
    late AppDatabase libreChat;
    late AppDatabase openWebUi;
    late AppDatabase direct;
    late NotingOwuiApi owui;

    Future<void> seed(AppDatabase database, String title) =>
        database.chatsDao.upsertServerChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: 'shared-chat',
            blob: <String, dynamic>{
              'title': title,
              'history': <String, dynamic>{
                'messages': <String, dynamic>{},
                'currentId': null,
              },
            },
            title: title,
            createdAt: 1,
            updatedAt: 1,
          ),
        );

    ProviderContainer signedIn(PrimaryAccountKind primary) {
      final container = ProviderContainer(
        overrides: [
          syncEngineProvider.overrideWith(() => engine),
          conversationsProvider.overrideWith(ListedConversations.new),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
          primaryAccountKindProvider.overrideWithValue(primary),
          libreChatDatabaseProvider.overrideWithValue(libreChat),
          appDatabaseProvider.overrideWithValue(openWebUi),
          directLocalDatabaseProvider.overrideWithValue(direct),
          apiServiceProvider.overrideWithValue(owui),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    String scopedTo(ChatStorageKind storage) =>
        ChatStorageIdentity(rawId: 'shared-chat', storage: storage).scopedId;

    setUp(() async {
      final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
      );
      libreChat = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChat.close);
      openWebUi = AppDatabase(NativeDatabase.memory());
      addTearDown(openWebUi.close);
      direct = AppDatabase(NativeDatabase.memory());
      addTearDown(direct.close);
      owui = NotingOwuiApi();
      addTearDown(owui.dispose);
      await seed(libreChat, 'Seed swap');
      await seed(openWebUi, 'Seed swap');
    });

    // CodeRabbit PRRT_kwDOPbNgI867t6Q3: an id that said "Open WebUI" lost
    // its owner on the way in, and LibreChat's chat changed instead.
    test('with LibreChat in charge, an Open WebUI one is not found, and '
        'LibreChat\'s chat is left alone', () async {
      final container = signedIn(PrimaryAccountKind.libreChat);
      final service = ChatsService(container, now: () => now);
      final turns = TurnsService(container, EventBus());
      addTearDown(turns.dispose);
      final notFound = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      );
      final id = scopedTo(ChatStorageKind.openWebUi);

      await expectLater(service.setPinned(id, value: true), notFound);
      await expectLater(service.setArchived(id, value: true), notFound);
      await expectLater(
        turns.deleteMessages(
          DeleteMessages(chatId: id, messageIds: const <String>['m-1']),
        ),
        notFound,
      );

      final row = await libreChat.chatsDao.getChat('shared-chat');
      expect(row?.pinned, isFalse);
      expect(row?.archived, isFalse);
      expect(owui.toggles, isEmpty);
    });

    test('with Open WebUI in charge, a LibreChat one is not found, and '
        'neither chat changes', () async {
      final container = signedIn(PrimaryAccountKind.openWebUi);
      final service = ChatsService(container, now: () => now);
      final turns = TurnsService(container, EventBus());
      addTearDown(turns.dispose);
      final notFound = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      );
      final id = scopedTo(ChatStorageKind.libreChat);

      await expectLater(service.setPinned(id, value: true), notFound);
      await expectLater(service.setArchived(id, value: true), notFound);
      await expectLater(
        turns.deleteMessages(
          DeleteMessages(chatId: id, messageIds: const <String>['m-1']),
        ),
        notFound,
      );

      for (final database in <AppDatabase>[libreChat, openWebUi]) {
        final row = await database.chatsDao.getChat('shared-chat');
        expect(row?.pinned, isFalse);
        expect(row?.archived, isFalse);
      }
      expect(owui.toggles, isEmpty);
    });
  });

  // CodeRabbit 4651867121: a pull's write of what it read before a pin or
  // archive made here could land between that change and its note.
  test('an Open WebUI pin or archive made here is noted before the chat is '
      'free for a pull to write', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    final locks = scoped.read(chatLocksProvider);
    // A pull's write, queued for the chat while the server takes the
    // change, checks as the pull does whether the chat changed here since
    // the pull began.
    final changedHere = <bool>[];
    owui.whileWriting = (id) {
      final since = db.chatsDao.localEnvelopeClock;
      unawaited(
        locks.runExclusive(
          id,
          () async =>
              changedHere.add(db.chatsDao.envelopeChangedSince(id, since)),
        ),
      );
    };
    final service = ChatsService(scoped, now: () => now);

    await service.setPinned('srv-chat', value: true);
    await service.setArchived('srv-chat', value: true);
    await locks.runExclusive('srv-chat', () async {});

    expect(owui.toggles, ['pin srv-chat', 'archive srv-chat']);
    expect(changedHere, [true, true]);

    // Named by an id scoped to its store (one an in-process host may hold),
    // the chat is the same one: its lock, its mark and its pull are under
    // the id the server and the sync know it by.
    owui.toggles.clear();
    changedHere.clear();
    final scopedId = ChatStorageIdentity(
      rawId: 'srv-chat',
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    await service.setPinned(scopedId, value: false);
    await service.setArchived(scopedId, value: false);
    await service.rename(scopedId, 'Seed packets');
    await locks.runExclusive('srv-chat', () async {});

    expect(owui.toggles, [
      'pin srv-chat',
      'archive srv-chat',
      'rename srv-chat',
    ]);
    expect(changedHere, [true, true]);
    expect(engine.pulled, ['srv-chat']);
  });

  // A folder move cleared the server's pin, and the check that puts it
  // back failed: the queued update still holds the pin to put back, the row
  // pinned. A later unpin the server takes is what that retry puts back;
  // one it refuses leaves the repair as it was.
  test('a later pin choice the server takes is what a pending pin repair '
      'puts back', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    await db.chatsDao.upsertServerChat(
      rows: const ChatRows(
        chat: ChatRowData(
          id: 'srv-chat',
          title: 'Seed packets',
          createdAt: 1,
          updatedAt: 1,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'srv-chat',
      pinned: const Value(true),
      enqueue: true,
    );
    final service = ChatsService(scoped, now: () => now);

    owui.pinRefused = StateError('Garden server away');
    await expectLater(
      service.setPinned('srv-chat', value: false),
      throwsA(anything),
    );
    expect((await db.chatsDao.getChat('srv-chat'))!.pinned, isTrue);

    owui.pinRefused = null;
    await service.setPinned('srv-chat', value: false);

    expect((await db.chatsDao.getChat('srv-chat'))!.pinned, isFalse);
    final queued = await db.outboxDao.pendingForChat('srv-chat');
    expect(queued.single.payload, contains('pinEdit'));
  });

  test('a pin the server takes as another account is signed in to is '
      'stored with the chats it was made in', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    // The account's database is opened again once it has closed.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final folder = Directory.systemTemp.createTempSync('conduit_pin');
    final databases = DatabaseManager(
      databaseDirectory: () async => folder,
      openDatabase: (name) =>
          AppDatabase(NativeDatabase(File('${folder.path}/$name.sqlite'))),
    );
    addTearDown(() async {
      await databases.closeAll();
      folder.deleteSync(recursive: true);
    });
    final accountA = databases.openForServerId('account-a');
    await accountA.chatsDao.upsertServerChat(
      rows: const ChatRows(
        chat: ChatRowData(
          id: 'srv-chat',
          title: 'Seed packets',
          createdAt: 1,
          updatedAt: 1,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
    );
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(accountA),
        databaseManagerProvider.overrideWithValue(databases),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    final service = ChatsService(scoped, now: () => now);
    final held = owui.pinHeld = Completer<void>();

    final pinning = service.setPinned('srv-chat', value: true);
    await owui.pinAsked.future;
    databases.openForServerId('account-b');
    // No milestone to wait for: room for a database closed under the
    // write, were it not leased, to finish closing first.
    await pumpEventQueue();
    held.complete();
    await pinning;

    if (databases.openForServerIdIfReady('account-a') case DatabaseOpenDeferred(
      :final retryAfter,
    )) {
      await retryAfter;
    }
    final reopened = databases.openForServerId('account-a');
    expect((await reopened.chatsDao.getChat('srv-chat'))!.pinned, isTrue);
  });

  test('archiving the Open WebUI chat the app shows leaves it once the '
      'server has taken it, as the sidebar\'s archive does; another chat '
      'shown, or an unarchive, stays', () async {
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    final service = ChatsService(scoped, now: () => now);
    final shown = scoped.read(activeConversationProvider.notifier);
    Conversation? shownWhileWriting;
    owui.whileWriting = (_) =>
        shownWhileWriting = scoped.read(activeConversationProvider);

    shown.set(_listed('other-chat', ChatStorageKind.openWebUi));
    await service.setArchived('srv-chat', value: true);
    expect(scoped.read(activeConversationProvider)?.id, 'other-chat');

    shown.set(_listed('srv-chat', ChatStorageKind.openWebUi));
    await service.setArchived('srv-chat', value: false);
    expect(scoped.read(activeConversationProvider)?.id, 'srv-chat');

    await service.setArchived('srv-chat', value: true);
    expect(shownWhileWriting?.id, 'srv-chat', reason: 'until the server took it');
    expect(scoped.read(activeConversationProvider), isNull);
  });

  test('a move is stored with the chat, over a pull that read it '
      'before', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.upsertEnvelopeStub(
      id: 'srv-chat',
      title: 'Seed swap',
      createdAt: 1,
      updatedAt: 1,
      folderId: const Value('folder-old'),
    );
    final owui = NotingOwuiApi();
    addTearDown(owui.dispose);
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(owui),
      ],
    );
    addTearDown(scoped.dispose);
    final service = ChatsService(scoped, now: () => now);

    for (final (folder, move) in [
      (
        'folder-one',
        () => service.move(
          const MoveChat(chatId: 'srv-chat', folderId: 'folder-one'),
        ),
      ),
      (
        'folder-two',
        () => service.bulk(
          const BulkChats(
            chatIds: ['srv-chat'],
            action: BulkChatAction.move,
            folderId: 'folder-two',
          ),
        ),
      ),
    ]) {
      final readAt = db.chatsDao.beginServerRead();
      await move();

      expect((await db.chatsDao.getChat('srv-chat'))!.folderId, folder);
      await scoped.read(chatLocksProvider).runExclusive(
        'srv-chat',
        () => db.chatsDao.mergeServerChat(
          readAt: readAt,
          server: ChatBlobMapper.blobToRows(
            chatId: 'srv-chat',
            blob: const {'title': 'Seed swap'},
            title: 'Seed swap',
            folderId: 'folder-old',
            createdAt: 1,
            updatedAt: 1,
          ),
        ),
      );
      expect((await db.chatsDao.getChat('srv-chat'))!.folderId, folder);
    }
    expect(owui.toggles, ['move srv-chat', 'move srv-chat']);
  });

  // Macroscope 4652079206: a pin that waited for the chat while another
  // account took over went to that account, and was noted in its database.
  test('an Open WebUI pin or archive stays with the account that asked for '
      'it', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final first = (api: NotingOwuiApi(), db: AppDatabase(NativeDatabase.memory()));
    final second = (api: NotingOwuiApi(), db: AppDatabase(NativeDatabase.memory()));
    for (final account in [first, second]) {
      addTearDown(account.db.close);
      addTearDown(account.api.dispose);
    }
    var account = first;
    var epoch = Object();
    final scoped = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWith((ref) => account.db),
        apiServiceProvider.overrideWith((ref) => account.api),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
      ],
    );
    addTearDown(scoped.dispose);
    void takeOver(({NotingOwuiApi api, AppDatabase db}) next) {
      account = next;
      epoch = Object();
      scoped
        ..invalidate(appDatabaseProvider)
        ..invalidate(apiServiceProvider)
        ..invalidate(openWebUiAuthSessionEpochProvider);
    }

    final service = ChatsService(scoped, now: () => now);

    // The second account takes over while the pin waits for the chat.
    final busy = Completer<void>();
    unawaited(
      scoped
          .read(chatLocksProvider)
          .runExclusive('srv-chat', () => busy.future),
    );
    final waiting = service.setPinned('srv-chat', value: true);
    takeOver(second);
    busy.complete();
    await expectLater(
      waiting,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(first.api.toggles, isEmpty);
    expect(second.api.toggles, isEmpty);

    // The first takes over again while the server takes the second's
    // archive.
    second.api.whileWriting = (_) => takeOver(first);
    await service.setArchived('srv-chat', value: true);

    expect(second.api.toggles, ['archive srv-chat']);
    expect(second.db.chatsDao.envelopeChangedSince('srv-chat', 0), isTrue);
    expect(first.db.chatsDao.envelopeChangedSince('srv-chat', 0), isFalse);
  });
}
