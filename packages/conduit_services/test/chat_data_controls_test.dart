@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _page = 'chat-data-controls';
const _open = SettingsPageOpen(
  pageId: _page,
  platform: SettingsPlatform.android,
  kinds: [],
);
const _file = DataImportRequest(path: 'synthetic-selection');
const _export = DataExportRequest(path: 'synthetic-destination');
const _entry = '{"id":"seed","chat":{"title":"Clockwork garden"}}';

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(advancedFeaturesEnabled: true);
}

final class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Sync extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

final class _Waits implements WebEmbedServerRuleWait {
  @override
  bool get unanswered => false;

  @override
  Stream<void> get changes => const Stream.empty();

  var asked = 0;

  @override
  void askNow() => asked++;

  @override
  void Function() begin() => () {};
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'paper',
          name: 'Paper',
          url: 'https://paper.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final requests = <String>[];
  final reached = Completer<void>();
  Completer<void>? hold;
  String? body;

  Future<void> _sent(String action, ApiAuthSnapshot? auth) async {
    expect(auth, isNotNull);
    requests.add(action);
    if (!reached.isCompleted) reached.complete();
    await hold?.future;
  }

  @override
  Future<Stream<List<int>>> openChatLibraryExport({
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    await _sent('export', authSnapshot);
    return Stream.value(utf8.encode(_entry));
  }

  @override
  Future<List<Map<String, dynamic>>> importChatsRaw(
    Uint8List body, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    this.body = utf8.decode(body);
    await _sent('restore', authSnapshot);
    return [
      {
        'id': 'restored',
        'user_id': 'owner',
        'chat': {'title': 'Clockwork garden'},
        'created_at': 1,
        'updated_at': 1,
      },
    ];
  }

  Future<bool> _bulk(String kind, ApiAuthSnapshot? auth) async {
    await _sent(kind, auth);
    return true;
  }

  @override
  Future<bool> archiveAllChatsRaw({ApiAuthSnapshot? authSnapshot}) =>
      _bulk('archive', authSnapshot);
  @override
  Future<bool> unarchiveAllChatsRaw({ApiAuthSnapshot? authSnapshot}) =>
      _bulk('unarchive', authSnapshot);
  @override
  Future<bool> unshareAllChatsRaw({ApiAuthSnapshot? authSnapshot}) =>
      _bulk('unshare', authSnapshot);
  @override
  Future<bool> deleteAllChatsRaw({ApiAuthSnapshot? authSnapshot}) =>
      _bulk('delete', authSnapshot);
}

final class _Destination implements ChatBackupDestination {
  final committed = Completer<void>();
  final release = Completer<void>();
  bool published = false;
  bool aborted = false;
  @override
  Future<void> write(String text) async {}
  @override
  Future<void> commit() {
    committed.complete();
    return release.future;
  }

  @override
  Future<void> abort() async => aborted = true;
  @override
  void publish() => published = true;
}

Iterable<SettingsRow> _rows(SettingsPage page) =>
    page.sections.expand((s) => s.rows);
SettingsRow _row(SettingsPage page, String action) =>
    _rows(page).singleWhere((r) => r.id.startsWith('chat-data.$action.'));

void main() {
  late ProviderContainer container;
  late _Waits waits;
  late AppDatabase db;
  late _Api api;
  late Object epoch;
  late String account;
  late Map<String, bool> permissions;
  Completer<void>? permissionGate;
  Completer<void>? requested;
  late ChatDataFiles files;
  late String document;
  late _Destination destination;

  setUp(() {
    epoch = Object();
    account = 'paper';
    permissions = {};
    permissionGate = null;
    requested = null;
    document = '[$_entry]';
    destination = _Destination();
    files = ChatDataFiles(
      pickImport: () async => 'synthetic-path',
      pickExport: () async => 'synthetic-path',
      read: (_) async => utf8.encode(document),
      stage: (_) => destination,
    );
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _Api();
    addTearDown(api.dispose);
    waits = _Waits();
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        appSettingsProvider.overrideWith(_Settings.new),
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'owner',
            username: 'Orchid',
            name: 'Orchid',
            email: 'orchid@example.invalid',
            role: 'user',
          ),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(PrimaryAccountKind.openWebUi, account),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        userPermissionsProvider.overrideWith((ref) async {
          if (requested != null && !requested!.isCompleted) {
            requested!.complete();
          }
          await permissionGate?.future;
          return {'chat': permissions};
        }),
        activeConversationProvider.overrideWith(_Active.new),
        syncEngineProvider.overrideWith(_Sync.new),
        webEmbedServerRuleWaitProvider.overrideWithValue(waits),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
  });

  void switchAccount() {
    epoch = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
  }

  test('each file direction needs an explicit host capability, even on direct calls', () async {
    final data = DataService(container);
    final summary = await data.summary();
    expect(summary.available, isTrue);
    expect(summary.canExport, isFalse);
    expect(summary.canImport, isFalse);
    expect(summary.canDelete, isTrue);
    for (final call in [
      () => data.export(_export),
      () => data.previewImport(_file),
      () => data.import(_file),
    ]) {
      await expectLater(
        call(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
    }
    final readOnly = await DataService(
      container,
      files: ChatDataFiles(read: files.read),
    ).summary();
    expect(readOnly.canImport, isTrue);
    expect(readOnly.canExport, isFalse);
    expect(api.requests, isEmpty);
  });

  test(
    'revoked permissions prevent all file access and delete after summary',
    () async {
      var touched = false;
      final data = DataService(
        container,
        files: ChatDataFiles(
          read: (_) async {
            touched = true;
            return utf8.encode(document);
          },
          stage: (_) {
            touched = true;
            return destination;
          },
        ),
      );
      expect((await data.summary()).canDelete, isTrue);
      permissions = {'export': false, 'import': false, 'delete': false};
      container.invalidate(userPermissionsProvider);
      expect((await data.export(_export)).failure, 'forbidden');
      expect((await data.previewImport(_file)).failure, 'forbidden');
      expect(
        (await data.deleteAll(const DataDeleteAll())).failure,
        'forbidden',
      );
      expect(touched, isFalse);
      expect(api.requests, isEmpty);
    },
  );

  test('the destination stays untouched if the account switches while closing the backup', () async {
    final data = DataService(container, files: files);
    await data.summary();
    final pending = data.export(_export);
    await destination.committed.future;
    switchAccount();
    destination.release.complete();
    expect((await pending).failure, 'ownerChanged');
    expect(destination.aborted, isTrue);
    expect(destination.published, isFalse);
  });

  test(
    'native file export round trips and only the previewed bytes are sent once',
    () async {
      final dir = Directory.systemTemp.createTempSync('synthetic_library');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/library.json');
      final data = DataService(container, files: localChatDataFiles);
      final other = Object();
      await data.summary();
      await data.summary(caller: other);
      expect((await data.export(DataExportRequest(path: file.path))).count, 1);
      final request = DataImportRequest(path: file.path);
      expect((await data.previewImport(request)).count, 1);
      expect((await data.import(request, caller: other)).failure, isNotNull);
      file.writeAsStringSync('[]');
      final result = await data.import(request);
      expect(result.failure, isNull);
      expect(result.stored, 1);
      expect(api.body, contains('Clockwork garden'));
      expect((await data.import(request)).failure, isNotNull);
      expect(api.requests, ['export', 'restore']);
      expect(dir.listSync(), hasLength(1));
    },
  );

  test(
    'an account switch between preview and confirmation drops the selection',
    () async {
      final data = DataService(container, files: files);
      await data.summary();
      expect((await data.previewImport(_file)).count, 1);
      switchAccount();
      expect((await data.import(_file)).failure, 'ownerChanged');
      await data.summary();
      expect((await data.import(_file)).failure, isNotNull);
      expect(api.requests, isEmpty);
    },
  );

  test(
    'a same-account refresh keeps the preview and the action in flight',
    () async {
      final data = DataService(container, files: files);
      await data.summary();
      api.hold = Completer<void>();
      final archiving = data.archiveAll();
      await api.reached.future;
      final refreshed = data.summary();
      expect((await data.unshareAll()).failure, 'failed');
      api.hold!.complete();
      expect((await archiving).failure, isNull);
      await refreshed;
      expect((await data.previewImport(_file)).count, 1);
      await data.sync();
      expect((await data.import(_file)).stored, 1);
      expect(api.requests, ['archive', 'restore']);
    },
  );

  test(
    'permissions returning across a switch cannot publish mixed summary counts',
    () async {
      requested = Completer<void>();
      permissionGate = Completer<void>();
      final data = DataService(container, files: files);
      final pending = data.summary();
      await requested!.future;
      switchAccount();
      permissionGate!.complete();
      await expectLater(
        pending,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect((await data.archiveAll()).failure, 'ownerChanged');
      expect(api.requests, isEmpty);
    },
  );

  test(
    'delete refuses new unsent edits even if a stale caller asks to discard',
    () async {
      final data = DataService(container);
      for (final id in ['seed', 'sprout']) {
        await db.chatsDao.upsertServerChat(
          rows: parseChatRowsWorker({
            'id': id,
            'user_id': 'owner',
            'chat': {'title': 'Seed'},
            'created_at': 1,
            'updated_at': 1,
          }),
          userId: 'owner',
        );
      }
      final shown = await data.summary();
      expect(shown.unsent, 0);
      Future<void> edit(String id) => db.chatsDao.updateEnvelopeWithOutbox(
        id,
        title: const Value('Draft'),
        enqueue: true,
      );
      DataDeleteAll discard(ChatDataSummary summary) => DataDeleteAll(
        discardUnsent: true,
        confirmationId: summary.confirmationId,
      );
      await edit('seed');
      expect((await data.deleteAll(discard(shown))).failure, 'pendingWork');
      expect(api.requests, isEmpty);
      final first = await data.summary();
      expect(first.unsent, 1);
      // Approval to discard one chat's edit is not approval for another's;
      // once a later summary has shown both, the first is not the one shown.
      await edit('sprout');
      expect((await data.deleteAll(discard(first))).failure, 'pendingWork');
      final second = await data.summary();
      expect(second.unsent, 2);
      expect((await data.deleteAll(discard(first))).failure, 'failed');
      expect(api.requests, isEmpty);
      final done = await data.deleteAll(discard(second));
      expect(done.count, 2);
      expect(done.deletedIds, unorderedEquals(['seed', 'sprout']));
      expect(await db.chatsDao.getChat('seed'), isNull);
      expect(api.requests, ['delete']);
    },
  );

  test('a discard names the summary this caller was shown last, or is '
      'refused and asked again, for its own reason', () async {
    final data = DataService(container);
    final window = Object();
    final other = Object();
    await db.chatsDao.upsertServerChat(
      rows: parseChatRowsWorker({
        'id': 'seed',
        'user_id': 'owner',
        'chat': {'title': 'Seed'},
        'created_at': 1,
        'updated_at': 1,
      }),
      userId: 'owner',
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'seed',
      title: const Value('Draft'),
      enqueue: true,
    );
    final older = await data.summary(caller: window);
    final elsewhere = await data.summary(caller: other);
    final latest = await data.summary(caller: window);
    expect(latest.unsent, 1);
    DataDeleteAll discard(ChatDataSummary summary) => DataDeleteAll(
      discardUnsent: true,
      confirmationId: summary.confirmationId,
    );
    for (final id in [
      null,
      'never-shown',
      older.confirmationId,
      elsewhere.confirmationId,
    ]) {
      expect(
        (await data.deleteAll(
          DataDeleteAll(discardUnsent: true, confirmationId: id),
          caller: window,
        )).failure,
        // Nothing moved: a plain failure, never a chat that changed.
        'failed',
        reason: '$id',
      );
    }
    // A window shown no summary, or forgotten since: nothing it may name.
    final forgotten = Object();
    final shownThere = await data.summary(caller: forgotten);
    data.forgetWindow(forgotten);
    for (final (caller, summary) in [
      (Object(), latest),
      (forgotten, shownThere),
    ]) {
      expect(
        (await data.deleteAll(discard(summary), caller: caller)).failure,
        'failed',
      );
    }
    // A window shown only the summary of no account (signed out): it holds
    // none, and no account changed.
    final signedOut = ProviderContainer(
      parent: container,
      overrides: [openWebUiAccountAvailableProvider.overrideWithValue(false)],
    );
    addTearDown(signedOut.dispose);
    final away = DataService(signedOut);
    expect((await away.summary()).available, isFalse);
    expect((await away.deleteAll(const DataDeleteAll())).failure, 'failed');
    expect((await away.archiveAll()).failure, 'failed');
    // A summary still held, whose work changed since.
    await db.chatsDao.updateEnvelopeWithOutbox(
      'seed',
      title: const Value('Second draft'),
      enqueue: true,
    );
    expect(
      (await data.deleteAll(discard(latest), caller: window)).failure,
      'pendingWork',
    );
    expect(api.requests, isEmpty);
    expect(await db.chatsDao.getChat('seed'), isNotNull);
    final again = await data.summary(caller: window);
    expect((await data.deleteAll(discard(again), caller: window)).count, 1);
    expect(api.requests, ['delete']);
    // The account changed since the window's last summary: said as that.
    final beforeSwitch = await data.summary(caller: window);
    switchAccount();
    expect(
      (await data.deleteAll(discard(beforeSwitch), caller: window)).failure,
      'ownerChanged',
    );
    expect(api.requests, ['delete']);
  });

  test('an older confirmation never loses a device-only chat a newer '
      'summary showed kept', () async {
    final data = DataService(container);
    Future<void> store(String id) => db.chatsDao.upsertServerChat(
      rows: parseChatRowsWorker({
        'id': id,
        'user_id': 'owner',
        'chat': {'title': 'Seed'},
        'created_at': 1,
        'updated_at': 1,
      }),
      userId: 'owner',
    );
    await store('seed');
    final first = await data.summary();
    // A chat made on this device only, then shown as kept.
    await store('local:sketch');
    final second = await data.summary();
    expect(second.localOnly, 1);
    // It reaches the server whole: nothing of it is unsent.
    await db.customStatement("DELETE FROM chats WHERE id = 'local:sketch'");
    await store('sketch');
    final result = await data.deleteAll(
      DataDeleteAll(confirmationId: first.confirmationId),
    );
    expect(result.failure, 'failed');
    expect(api.requests, isEmpty);
    expect(await db.chatsDao.getChat('sketch'), isNotNull);
  });

  test('Sync Now, then Delete All with what it showed', () async {
    final data = DataService(container);
    await db.chatsDao.upsertServerChat(
      rows: parseChatRowsWorker({
        'id': 'seed',
        'user_id': 'owner',
        'chat': {'title': 'Seed'},
        'created_at': 1,
        'updated_at': 1,
      }),
      userId: 'owner',
    );
    await data.summary();
    final synced = await data.sync();
    // A page that waits for the admin's rule has it asked for.
    expect(waits.asked, 1);
    expect(synced.confirmationId, isNotNull);
    final result = await data.deleteAll(
      DataDeleteAll(confirmationId: synced.confirmationId),
    );
    expect(result.failure, isNull);
    expect(result.count, 1);
    expect(api.requests, ['delete']);
  });

  for (final action in [
    'restore',
    'archive',
    'unarchive',
    'unshare',
    'delete',
  ]) {
    test(
      'a primary account switch away and back during $action discards the reply',
      () async {
        final data = DataService(container, files: files);
        await db.chatsDao.upsertServerChat(
          rows: parseChatRowsWorker({
            'id': 'seed',
            'user_id': 'owner',
            'chat': {'title': 'Seed'},
            'created_at': 1,
            'updated_at': 1,
          }),
          userId: 'owner',
          shareId: 'sample',
        );
        await data.summary();
        if (action == 'restore') await data.previewImport(_file);
        api.hold = Completer<void>();
        final pending = switch (action) {
          'archive' => data.archiveAll(),
          'unarchive' => data.unarchiveAll(),
          'unshare' => data.unshareAll(),
          'delete' => data.deleteAll(const DataDeleteAll()),
          _ => data.import(_file),
        };
        await api.reached.future;
        for (final id in ['ink', 'paper']) {
          account = id;
          container.invalidate(primaryAccountProvider);
          container.read(primaryAccountProvider);
        }
        api.hold!.complete();
        final result = await pending;
        expect(result.failure, 'ownerChanged');
        expect(result.count, 0);
        expect(api.requests, [action]);
        expect(await db.chatsDao.getChat('restored'), isNull);
        final original = await db.chatsDao.getChat('seed');
        expect(original?.archived, isFalse);
        expect(original?.shareId, 'sample');
      },
    );
  }

  group('settingsPages', () {
    late EventBus events;
    late SettingsPagesService pages;
    final latest = <String, SettingsPage>{};
    setUp(() {
      events = EventBus();
      latest.clear();
    });
    void start(ChatDataFiles capabilities) {
      pages = SettingsPagesService(
        container,
        events: events,
        chatDataFiles: capabilities,
      );
      addTearDown(pages.close);
    }

    Future<SettingsPage> open(String id) async {
      events.attach(
        id,
        (event) => latest[id] = SettingsPage.fromJson(event.payload),
      );
      latest[id] = pages.open(id, _open);
      await db.chatsDao.serverWideScope('owner');
      await pumpEventQueue();
      return latest[id]!;
    }

    Future<SettingsPage> act(
      String window,
      SettingsRow row, [
      String? selection,
    ]) => pages.act(
      window,
      SettingsPageAct(
        pageId: _page,
        rowId: row.id,
        value: selection == null ? null : SettingsValue(text: selection),
      ),
    );

    test(
      'a file-capable daemon with no in-process picker rejects injected paths',
      () async {
        start(localChatDataFiles);
        final page = await open('one');
        expect(_row(page, 'import').disabled, isTrue);
        expect(_row(page, 'export').disabled, isTrue);
        final answer = await act('one', _row(page, 'import'), 'untrusted');
        expect(answer, page);
        expect(api.requests, isEmpty);
      },
    );

    test(
      'a picker returning after the window leaves is discarded before reading',
      () async {
        final picked = Completer<String?>();
        final waiting = Completer<void>();
        var reads = 0;
        start(
          ChatDataFiles(
            pickImport: () {
              waiting.complete();
              return picked.future;
            },
            read: (_) async {
              reads++;
              return utf8.encode(document);
            },
          ),
        );
        final page = await open('one');
        final pending = act('one', _row(page, 'import'));
        await waiting.future;
        pages.leave('one', const SettingsPageRef(pageId: _page));
        final other = await open('two');
        await act('two', _row(other, 'archive'));
        picked.complete('synthetic-selection');
        await pending;
        expect(reads, 0);
        expect(api.requests, ['archive']);
      },
    );

    test(
      'an embedded host without pickers disables files but can archive',
      () async {
        start(const ChatDataFiles());
        final page = await open('one');
        expect(_row(page, 'export').disabled, isTrue);
        expect(_row(page, 'import').disabled, isTrue);
        await act('one', _row(page, 'export'), 'synthetic-path');
        expect(_row(page, 'delete').destructive, isTrue);
        await act('one', _row(page, 'archive'));
        expect(api.requests, ['archive']);
      },
    );

    test(
      'preview belongs to one visit and a cancel invalidates its confirmation',
      () async {
        start(files);
        final page = await open('one');
        final other = await open('two');
        final preview = await act('one', _row(page, 'import'));
        final confirm = _row(preview, 'restore');
        expect(confirm.confirmMessage, contains('Orchid'));
        expect(jsonEncode(preview.toJson()), isNot(contains('synthetic-path')));
        expect(
          jsonEncode(preview.toJson()),
          isNot(contains('Clockwork garden')),
        );
        await act('two', confirm);
        expect(_row(other, 'archive').disabled, isFalse);
        final cancelled = await act('one', _row(preview, 'cancel'));
        await act('one', confirm);
        final second = await act('one', _row(cancelled, 'import'));
        await act('one', confirm);
        expect(api.requests, isEmpty);
        document = '[]';
        await act('one', _row(second, 'restore'));
        expect(api.requests, ['restore']);
        expect(api.body, contains('Clockwork garden'));
      },
    );

    for (final mode in const ['afterOpen', 'duringOpen', 'claimedAfterOpen']) {
      test('delete follows queued response running state ($mode)', () async {
        await db.chatsDao.upsertServerChat(
          rows: parseChatRowsWorker({
            'id': 'seed',
            'user_id': 'owner',
            'chat': {'title': 'Seed'},
            'created_at': 1,
            'updated_at': 1,
          }),
          userId: 'owner',
        );
        final seq = await db.transaction(
          () => db.outboxDao.enqueue(
            kind: OutboxKind.requestCompletion,
            chatId: 'seed',
            payload: const RequestCompletionPayload(
              assistantMessageId: 'reply',
              model: 'model',
            ).toJson(),
          ),
        );
        Future<void> markInFlight() =>
            (db.update(db.outboxOps)..where((t) => t.seq.equals(seq))).write(
              const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
            );
        if (mode != 'claimedAfterOpen') {
          await markInFlight();
        }
        start(files);
        if (mode == 'duringOpen') {
          // End the response right after the initial scope query is queued,
          // before a post-scope stream subscription can receive its first row.
          events.attach(
            'one',
            (event) => latest['one'] = SettingsPage.fromJson(event.payload),
          );
          latest['one'] = pages.open('one', _open);
          await db.outboxDao.markDone(seq);
        } else if (mode == 'claimedAfterOpen') {
          expect(_row(await open('one'), 'delete').disabled, isFalse);
          await markInFlight();
          await db.chatsDao.serverWideScope('owner');
          await pumpEventQueue();
          expect(_row(latest['one']!, 'delete').disabled, isTrue);
          await db.outboxDao.markDone(seq);
        } else {
          expect(_row(await open('one'), 'delete').disabled, isTrue);
          await db.outboxDao.markDone(seq);
        }
        await db.chatsDao.serverWideScope('owner');
        await pumpEventQueue();
        await db.chatsDao.serverWideScope('owner');
        await pumpEventQueue();
        expect(_row(latest['one']!, 'delete').disabled, isFalse);
      });
    }

    test(
      'a stale picker or confirmation cannot act on a reopened page',
      () async {
        start(files);
        final first = await open('one');
        switchAccount();
        await pumpEventQueue();
        expect(_rows(latest['one']!).single.kind, SettingsRowKind.info);
        events.detach('one');
        await open('one');
        await act('one', _row(first, 'archive'));
        await act('one', _row(first, 'export'), 'selection');
        expect(api.requests, isEmpty);
      },
    );

    test('an in-flight export cannot publish after switching or leak in a changed event', () async {
      start(files);
      final page = await open('one');
      final pending = act('one', _row(page, 'export'));
      await destination.committed.future;
      switchAccount();
      await pumpEventQueue();
      expect(_rows(latest['one']!).single.kind, SettingsRowKind.info);
      destination.release.complete();
      await expectLater(
        pending,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(destination.published, isFalse);
      expect(destination.aborted, isTrue);
      expect(_rows(latest['one']!).single.kind, SettingsRowKind.info);
      expect(jsonEncode(latest['one']!.toJson()), isNot(contains('Orchid')));
    });
  });

  group('an exported backup', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('conduitd_backup'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('is in place only once it is delivered', () async {
      final target = File('${dir.path}/chats.json')
        ..writeAsStringSync('the backup from before');
      final sink = BackupFileSink(target);
      await sink.write('[]\n');
      await sink.commit();
      // Core's last check after commit stops it: nothing is delivered.
      await sink.abort();
      expect(target.readAsStringSync(), 'the backup from before');
      expect(dir.listSync(), hasLength(1));

      final next = BackupFileSink(target);
      await next.write('[]\n');
      await next.commit();
      next.publish();
      expect(target.readAsStringSync(), '[]\n');
      expect(dir.listSync(), hasLength(1));
    });
  });
}
