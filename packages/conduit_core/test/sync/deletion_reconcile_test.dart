import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/pull_sync.dart'
    show kOpenWebUiChatListPageSize;
import 'package:conduit_core/sync/sends_ahead.dart';
import 'package:conduit_core/sync/sync_api_client.dart' show SyncApiClient;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

class FakeSyncClock implements SyncClock {
  int now = 0;
  @override
  int nowEpochSeconds() => now;
}

/// A client whose session dies after enumeration but before the purge phase.
class _SessionDyingClient extends FakeSyncApiClient {
  _SessionDyingClient(super.server);

  var pageOneCalls = 0;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) {
    if (page == 1) {
      pageOneCalls++;
      if (pageOneCalls > 1) {
        throw StateError('injected main list failure (liveness)');
      }
    }
    return super.getChatListPage(page);
  }
}

/// A client that models broken pagination by returning page 1 for every main
/// list page request.
class _RepeatingFirstPageClient extends FakeSyncApiClient {
  _RepeatingFirstPageClient(super.server);

  final pages = <int>[];

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) {
    pages.add(page);
    if (page > 2) {
      throw StateError('pagination did not stop after a duplicate full page');
    }
    return super.getChatListPage(1);
  }
}

/// A client whose preflight liveness check succeeds, then the per-chat probe
/// sees a real auth failure rather than the vendored NOT_FOUND 401.
class _AuthFailingProbeClient extends FakeSyncApiClient {
  _AuthFailingProbeClient(
    super.server, {
    this.authFailureAfterSuccessfulProbes = 0,
    this.statusCode = 401,
  });

  final int authFailureAfterSuccessfulProbes;
  final int statusCode;

  @override
  Future<bool> probeChatExists(String id) async {
    probeChatExistsCalls++;
    await Future<void>.delayed(Duration.zero);
    if (probeChatExistsCalls <= authFailureAfterSuccessfulProbes) {
      return false;
    }
    final requestOptions = RequestOptions(path: '/api/v1/chats/$id');
    throw DioException(
      requestOptions: requestOptions,
      response: Response<Map<String, dynamic>>(
        requestOptions: requestOptions,
        statusCode: statusCode,
        data: const {'detail': 'token expired'},
      ),
    );
  }
}

/// Runs [whileAsked] while the server is asked whether a chat is still there.
class _ProbeHookClient extends FakeSyncApiClient {
  _ProbeHookClient(super.server, this.whileAsked);

  final Future<void> Function() whileAsked;

  @override
  Future<bool> probeChatExists(String id) async {
    await whileAsked();
    return super.probeChatExists(id);
  }
}

/// Asks whether a chat is still there once the messages going out have passed.
class _AfterSendsClient extends FakeSyncApiClient implements KnowsSends {
  _AfterSendsClient(super.server);

  @override
  final sendsAhead = SendsAhead();

  @override
  Future<bool> probeChatExists(String id) async {
    await sendsAhead.letThemPass();
    return super.probeChatExists(id);
  }

  @override
  SyncApiClient afterSends() => this;

  @override
  Future<SyncApiClient> sendsPassed() async {
    await sendsAhead.letThemPass();
    return FakeSyncApiClient(server);
  }
}

/// Runs [whileListLoads] after the server answers the first main list page
/// and before the reconcile sees it, like a read made on this device
/// meanwhile.
class _ListHookClient extends FakeSyncApiClient {
  _ListHookClient(super.server);

  Future<void> Function()? whileListLoads;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    final items = await super.getChatListPage(page);
    final hook = whileListLoads;
    whileListLoads = null;
    await hook?.call();
    return items;
  }
}

/// Seeds a server-keyed (NON-`local:`) chat row directly, body-synced, clean.
Future<void> seedServerChat(
  AppDatabase db, {
  required String id,
  bool deleted = false,
  int updatedAt = 100,
}) async {
  await db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: 'Title $id',
          createdAt: 50,
          updatedAt: updatedAt,
          serverUpdatedAt: Value(updatedAt),
          dirty: const Value(false),
          deleted: Value(deleted),
          bodySynced: const Value(true),
          rawExtra: const Value('{}'),
          blobMeta: const Value('{}'),
        ),
      );
}

void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late ConversationLocks locks;
  late FakeSyncClock clock;
  late DeletionReconcile reconcile;
  late List<String> purgedIds;
  late Set<String> inBox;
  late List<String> lost;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = ConversationLocks();
    clock = FakeSyncClock()..now = 1_000_000;
    purgedIds = <String>[];
    inBox = {};
    lost = [];
    reconcile = DeletionReconcile(
      client: client,
      db: db,
      locks: locks,
      clock: clock,
      onPurged: purgedIds.add,
      boxHolds: inBox.contains,
      onChangeLost: (_, title) => lost.add(title),
    );
  });

  tearDown(() async {
    await db.close();
  });

  Map<String, dynamic> blobFor(String id) => <String, dynamic>{
    'id': '',
    'title': 'Title $id',
    'history': <String, dynamic>{
      'messages': <String, dynamic>{},
      'currentId': null,
    },
  };

  test('a chat is not locked while a message goes out', () async {
    await seedServerChat(db, id: 'ghost');
    final client = _AfterSendsClient(server);
    final message = client.sendsAhead.begin();
    final run = DeletionReconcile(
      client: client,
      db: db,
      locks: locks,
      clock: clock,
    ).run(ReconcileReason.manualRefresh);
    await pumpEventQueue();

    var free = false;
    final locked = locks.runExclusive('ghost', () async => free = true);
    await pumpEventQueue();
    check(free).isTrue();

    message.end();
    await locked;
    check((await run).purged).equals(1);
  });

  group('pagination absence is NOT a delete signal', () {
    test('manual reconcile restores a server title changed without a timestamp bump', () async {
      await seedServerChat(db, id: 'retitled', updatedAt: 100);
      server.seedChat(
        id: 'retitled',
        blob: <String, dynamic>{
          ...blobFor('retitled'),
          'title': 'Generated on server',
        },
        createdAt: 50,
        updatedAt: 100,
      );

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.ran).isTrue();
      final row = await db.chatsDao.getChat('retitled');
      check(row).isNotNull();
      check(row!.title).equals('Generated on server');
      check(row.updatedAt).equals(100);
    });

    test('a chat the server has given no title keeps its own', () async {
      await seedServerChat(db, id: 'unnamed', updatedAt: 100);
      server.seedChat(
        id: 'unnamed',
        blob: <String, dynamic>{...blobFor('unnamed'), 'title': 'New Chat'},
        createdAt: 50,
        updatedAt: 100,
      );

      await reconcile.run(ReconcileReason.manualRefresh);

      check((await db.chatsDao.getChat('unnamed'))!.title)
          .equals('Title unnamed');
    });

    test('manual title reconcile preserves a pending local rename', () async {
      await seedServerChat(db, id: 'locally-retitled', updatedAt: 100);
      await db.chatsDao.updateEnvelopeWithOutbox(
        'locally-retitled',
        title: const Value('Keep my title'),
        updatedAt: const Value(101),
        enqueue: false,
      );
      server.seedChat(
        id: 'locally-retitled',
        blob: <String, dynamic>{
          ...blobFor('locally-retitled'),
          'title': 'Generated on server',
        },
        createdAt: 50,
        updatedAt: 100,
      );

      await reconcile.run(ReconcileReason.manualRefresh);

      final row = await db.chatsDao.getChat('locally-retitled');
      check(row).isNotNull();
      check(row!.title).equals('Keep my title');
      check(row.dirty).isTrue();
    });

    test(
      'server list enumeration stops when a full page adds no new ids',
      () async {
        for (var i = 0; i < kOpenWebUiChatListPageSize; i++) {
          final id = 'chat-${i.toString().padLeft(2, '0')}';
          server.seedChat(
            id: id,
            blob: blobFor(id),
            createdAt: 50,
            updatedAt: 100 + i,
          );
          await seedServerChat(db, id: id);
        }
        final repeatingClient = _RepeatingFirstPageClient(server);
        reconcile = DeletionReconcile(
          client: repeatingClient,
          db: db,
          locks: locks,
          clock: clock,
        );

        final result = await reconcile.run(ReconcileReason.manualRefresh);

        check(result.ran).isTrue();
        check(result.candidates).equals(0);
        check(result.purged).equals(0);
        check(repeatingClient.pages).deepEquals([1, 2]);
      },
    );

    test('a chat present on the server but absent from the page set is NOT '
        'purged — the probe confirms it still exists', () async {
      // Both chats exist on the server AND locally.
      for (final id in ['present', 'gappy']) {
        server.seedChat(
          id: id,
          blob: blobFor(id),
          createdAt: 50,
          updatedAt: 100,
        );
        await seedServerChat(db, id: id);
      }

      // Model a pagination race/gap: 'gappy' is dropped from BOTH list
      // enumerations (so the diff flags it as a candidate) while the per-chat
      // probe still finds it on the server.
      client.hideFromListIds.add('gappy');

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.ran).isTrue();
      check(result.candidates).equals(1); // gappy was a candidate
      check(result.purged).equals(0); // but probe found it -> NOT purged
      check(result.skipped).equals(1);
      check(client.probeChatExistsCalls).equals(1);

      // Both chats survive.
      check(await db.chatsDao.getChat('present')).isNotNull();
      check(await db.chatsDao.getChat('gappy')).isNotNull();
    });
  });

  group('read state on list rows', () {
    test(
      'a chat marked unread elsewhere shows unread after reconcile',
      () async {
        await seedServerChat(db, id: 'kept-for-later', updatedAt: 100);
        await db.chatsDao.setLastReadAt('kept-for-later', 300);
        server.seedChat(
          id: 'kept-for-later',
          blob: blobFor('kept-for-later'),
          createdAt: 50,
          updatedAt: 100,
          lastReadAt: 0,
        );

        await reconcile.run(ReconcileReason.manualRefresh);

        final row = await db.chatsDao.getChat('kept-for-later');
        check(row!.lastReadAt).equals(0);
        check(row.updatedAt).equals(100);
      },
    );

    test('an older server read never undoes a newer local read', () async {
      await seedServerChat(db, id: 'read-here', updatedAt: 100);
      await db.chatsDao.setLastReadAt('read-here', 300);
      server.seedChat(
        id: 'read-here',
        blob: blobFor('read-here'),
        createdAt: 50,
        updatedAt: 100,
        lastReadAt: 200,
      );

      await reconcile.run(ReconcileReason.manualRefresh);

      check((await db.chatsDao.getChat('read-here'))!.lastReadAt).equals(300);
    });

    test('a read made here while the list loads is kept', () async {
      final hookClient = _ListHookClient(server);
      reconcile = DeletionReconcile(
        client: hookClient,
        db: db,
        locks: locks,
        clock: clock,
      );
      await seedServerChat(db, id: 'opened-now', updatedAt: 100);
      await db.chatsDao.setLastReadAt('opened-now', 300);
      server.seedChat(
        id: 'opened-now',
        blob: blobFor('opened-now'),
        createdAt: 50,
        updatedAt: 100,
        lastReadAt: 0,
      );
      hookClient.whileListLoads = () =>
          db.chatsDao.setLastReadAt('opened-now', 600);

      await reconcile.run(ReconcileReason.manualRefresh);

      check((await db.chatsDao.getChat('opened-now'))!.lastReadAt).equals(600);
    });

    test('an unread whose request lands after the list is kept', () async {
      final hookClient = _ListHookClient(server);
      reconcile = DeletionReconcile(
        client: hookClient,
        db: db,
        locks: locks,
        clock: clock,
      );
      await seedServerChat(db, id: 'marked-here', updatedAt: 100);
      await db.chatsDao.setLastReadAt('marked-here', 300);
      server.seedChat(
        id: 'marked-here',
        blob: blobFor('marked-here'),
        createdAt: 50,
        updatedAt: 100,
        lastReadAt: 300,
      );
      final previous = await db.chatsDao.markUnread('marked-here');
      hookClient.whileListLoads = () async {
        server.markChatUnread('marked-here');
        await db.chatsDao.finishUnread(
          'marked-here',
          refused: false,
          previous: previous,
        );
      };

      await reconcile.run(ReconcileReason.manualRefresh);

      check((await db.chatsDao.getChat('marked-here'))!.lastReadAt).equals(0);
    });
  });

  group('confirmed server delete purges after reconcile', () {
    test('a true server 404 (gone) purges the local chat + its pending ops', () async {
      server.seedChat(
        id: 'alive',
        blob: blobFor('alive'),
        createdAt: 50,
        updatedAt: 100,
      );
      await seedServerChat(db, id: 'alive');

      // 'ghost' exists locally but NOT on the server: absent from the list AND
      // the probe reports gone (404).
      await seedServerChat(db, id: 'ghost');
      client.nullChatIds.add('ghost'); // probe -> false (gone)

      // A stale pending op for the ghost should be dropped on purge.
      await db
          .into(db.outboxOps)
          .insert(
            OutboxOpsCompanion.insert(
              kind: OutboxKind.updateChat.name,
              chatId: const Value('ghost'),
              payload: const Value('{}'),
            ),
          );

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.purged).equals(1);
      check(result.candidates).equals(1);
      check(await db.chatsDao.getChat('ghost')).isNull();
      check(await db.chatsDao.getChat('alive')).isNotNull();
      // What else holds something of it is told which chat went.
      check(purgedIds).deepEquals(<String>['ghost']);
      final ops = await db.outboxDao.pendingForChat('ghost');
      check(ops).isEmpty();
    });

    test(
      'a 401 NOT_FOUND (vendored normal-user not-ours) also counts as gone',
      () async {
        // A surviving server chat keeps the candidate fraction under the safety
        // valve threshold.
        for (final id in ['s1', 's2', 's3']) {
          server.seedChat(
            id: id,
            blob: blobFor(id),
            createdAt: 50,
            updatedAt: 100,
          );
          await seedServerChat(db, id: id);
        }
        await seedServerChat(db, id: 'ghost401');
        client.probe401GoneIds.add('ghost401');

        final result = await reconcile.run(ReconcileReason.manualRefresh);
        check(result.purged).equals(1);
        check(await db.chatsDao.getChat('ghost401')).isNull();
      },
    );

    for (final (role, dirty, stays) in [
      ('user', true, true),
      ('user', false, false),
      ('assistant', true, false),
    ]) {
      test('a chat that is gone ${stays ? 'stays' : 'goes'} with '
          '${dirty ? 'an unsent' : 'a sent'} $role message', () async {
        await seedServerChat(db, id: 'ghost');
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: 'm1',
                chatId: 'ghost',
                role: role,
                content: 'Any egrets?',
                createdAt: 60,
                orderIndex: 0,
                payload: '{}',
                dirty: Value(dirty),
              ),
            );
        client.nullChatIds.add('ghost');

        await reconcile.run(ReconcileReason.manualRefresh);

        check(await db.messagesDao.getForChat('ghost')).length
            .equals(stays ? 1 : 0);
        check(purgedIds).deepEquals([if (!stays) 'ghost']);
      });
    }

    group('a chat let go with a change of it', () {
      Future<void> edit() => db.chatsDao.patchChatParamsWithOutbox(
        'ghost',
        set: const {'temperature': 0.4},
        remove: const [],
        updatedAt: 110,
      );
      Future<int> claim() async => (await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: clock.now,
        busyChatIds: {},
      ))!.seq;

      for (final (what, said, before)
          in <(String, bool, Future<void> Function())>[
            ('none was made', false, () async {}),
            ('it waits', true, edit),
            (
              'it is on its way',
              true,
              () async {
                await edit();
                await claim();
              },
            ),
            (
              'it was told as refused, and is still being set aside',
              false,
              () async {
                await edit();
                db.outboxDao.noteRefusalTold(await claim());
              },
            ),
            (
              'it was set aside',
              false,
              () async {
                await edit();
                await db.outboxDao.markParked(await claim(), error: 'refused');
              },
            ),
            (
              'a refused one goes again',
              true,
              () async {
                await edit();
                final seq = await claim();
                db.outboxDao.noteRefusalTold(seq);
                await db.outboxDao.markFailedRetryable(
                  seq,
                  error: 'refused',
                  nextAttemptAt: clock.now,
                );
                check(await claim()).equals(seq);
              },
            ),
          ]) {
        test('is ${said ? 'told' : 'not told'} when $what', () async {
          await seedServerChat(db, id: 'ghost');
          await before();
          client.probe401GoneIds.add('ghost');

          await reconcile.run(ReconcileReason.manualRefresh);

          check(await db.chatsDao.getChat('ghost')).isNull();
          check(lost).deepEquals([if (said) 'Title ghost']);
        });
      }

      test('is not told once the chat was deleted here meanwhile', () async {
        await seedServerChat(db, id: 'ghost');
        await edit();
        await claim();
        final deleting = _ProbeHookClient(
          server,
          () => db.chatsDao.tombstoneWithOutbox('ghost'),
        );

        await DeletionReconcile(
          client: deleting,
          db: db,
          locks: locks,
          clock: clock,
          onChangeLost: (_, title) => lost.add(title),
        ).run(ReconcileReason.manualRefresh);

        check(deleting.probeChatExistsCalls).equals(1);
        check(lost).isEmpty();
      });
    });

    for (final (what, unsent)
        in <(String, Future<void> Function(AppDatabase)?)>[
          ('nothing unsent', null),
          (
            'a change',
            (db) => (db.update(db.chats)..where((t) => t.id.equals('ghost')))
                .write(const ChatsCompanion(dirty: Value(true))),
          ),
          (
            'a message to be sent',
            (db) => db.outboxDao.enqueue(
              kind: OutboxKind.requestCompletion,
              chatId: 'ghost',
              payload: const {
                'assistantMessageId': 'a1',
                'model': 'model-1',
                'toolIds': <String>[],
              },
            ),
          ),
          (
            'a draft',
            (db) => db.composerDraftsDao.saveDraft(
              scope: 'chat',
              chatId: 'ghost',
              content: 'Any egrets?',
              updatedAt: 60,
            ),
          ),
          (
            'files or notes in its message box',
            (_) async => inBox.add('ghost'),
          ),
          (
            'a recording',
            (db) => db
                .into(db.composerRecordings)
                .insert(
                  ComposerRecordingsCompanion.insert(
                    id: 'r1',
                    scope: 'chat',
                    chatId: 'ghost',
                    createdAt: 60,
                  ),
                ),
          ),
        ]) {
      test('a chat that only seems gone, with $what, '
          '${unsent == null ? 'goes' : 'stays'}', () async {
        await seedServerChat(db, id: 'ghost');
        await unsent?.call(db);
        client.seemsGoneIds.add('ghost');

        await reconcile.run(ReconcileReason.manualRefresh);

        check(await db.chatsDao.getChat('ghost') != null)
            .equals(unsent != null);
        check(purgedIds).deepEquals([if (unsent == null) 'ghost']);
      });
    }

    test('a session that dies mid-run (liveness ping fails) ABORTS without '
        'purging any candidate or advancing the throttle', () async {
      // Three live server chats keep the candidate fraction under the safety
      // valve; one ghost would otherwise be purged.
      for (final id in ['s1', 's2', 's3']) {
        server.seedChat(
          id: id,
          blob: blobFor(id),
          createdAt: 50,
          updatedAt: 100,
        );
        await seedServerChat(db, id: id);
      }
      await seedServerChat(db, id: 'ghost401');

      // The probe would report the ghost gone (a 401), but the SESSION is dead
      // before the purge phase. The single pre-purge liveness check must catch
      // it and abort.
      final dying = _SessionDyingClient(server)
        ..probe401GoneIds.add('ghost401');
      final dyingReconcile = DeletionReconcile(
        client: dying,
        db: db,
        locks: locks,
        clock: clock,
      );

      final result = await dyingReconcile.run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(result.skipped).equals(1);
      check(dying.probeChatExistsCalls).equals(0);
      // The ghost is NOT purged — its 401 was ambiguous with the dead token.
      check(await db.chatsDao.getChat('ghost401')).isNotNull();
      // Throttle not advanced: a later authenticated run retries.
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
    });

    test(
      'liveness is checked once for multiple confirmed-gone candidates',
      () async {
        for (final id in ['s1', 's2', 's3']) {
          server.seedChat(
            id: id,
            blob: blobFor(id),
            createdAt: 50,
            updatedAt: 100,
          );
          await seedServerChat(db, id: id);
        }
        for (final id in ['ghost-a', 'ghost-b']) {
          await seedServerChat(db, id: id);
        }

        client.probe401GoneIds.addAll(['ghost-a', 'ghost-b']);

        final result = await reconcile.run(ReconcileReason.manualRefresh);

        check(result.aborted).isFalse();
        check(result.purged).equals(2);
        check(result.skipped).equals(0);
        check(client.probeChatExistsCalls).equals(2);
        // One main-list fetch for enumeration, one for the pre-purge liveness
        // check; not one liveness request per candidate.
        check(client.chatListPageRequests).equals(2);
        check(await db.chatsDao.getChat('ghost-a')).isNull();
        check(await db.chatsDao.getChat('ghost-b')).isNull();
      },
    );

    test(
      'a transient probe error SKIPS (does not purge) the candidate',
      () async {
        for (final id in ['s1', 's2', 's3']) {
          server.seedChat(
            id: id,
            blob: blobFor(id),
            createdAt: 50,
            updatedAt: 100,
          );
          await seedServerChat(db, id: id);
        }
        await seedServerChat(db, id: 'flaky');
        client.probeThrowIds.add('flaky');

        final result = await reconcile.run(ReconcileReason.manualRefresh);
        check(result.purged).equals(0);
        check(result.skipped).equals(1);
        // Survives this run; reconcile is best-effort + re-runs.
        check(await db.chatsDao.getChat('flaky')).isNotNull();
      },
    );

    test(
      'a terminal probe auth failure aborts without advancing the throttle',
      () async {
        final authFailing = _AuthFailingProbeClient(server);
        final authFailingReconcile = DeletionReconcile(
          client: authFailing,
          db: db,
          locks: locks,
          clock: clock,
        );
        await seedServerChat(db, id: 'auth-failed');

        final result = await authFailingReconcile.run(
          ReconcileReason.manualRefresh,
        );

        check(result.aborted).isTrue();
        check(result.purged).equals(0);
        check(result.skipped).equals(1);
        check(authFailing.probeChatExistsCalls).equals(1);
        check(await db.chatsDao.getChat('auth-failed')).isNotNull();
        check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
      },
    );

    test(
      'a mid-loop terminal auth failure aborts without advancing the throttle',
      () async {
        final authFailing = _AuthFailingProbeClient(
          server,
          authFailureAfterSuccessfulProbes: 1,
        );
        final authFailingReconcile = DeletionReconcile(
          client: authFailing,
          db: db,
          locks: locks,
          clock: clock,
        );
        await seedServerChat(db, id: 'ghost-1');
        await seedServerChat(db, id: 'ghost-2');

        final result = await authFailingReconcile.run(
          ReconcileReason.manualRefresh,
        );

        check(result.aborted).isTrue();
        check(result.purged).equals(1);
        check(result.skipped).equals(1);
        check(authFailing.probeChatExistsCalls).equals(2);
        final remaining = [
          await db.chatsDao.getChat('ghost-1'),
          await db.chatsDao.getChat('ghost-2'),
        ].whereType<ChatRow>().toList();
        check(remaining.length).equals(1);
        check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
      },
    );
  });

  group('local: chats are never candidates', () {
    test('a local:-keyed chat absent from the server is left alone', () async {
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'local:fresh',
              title: 'Fresh',
              createdAt: 50,
              updatedAt: 100,
              dirty: const Value(true),
              bodySynced: const Value(true),
              rawExtra: const Value('{}'),
              blobMeta: const Value('{}'),
            ),
          );

      final result = await reconcile.run(ReconcileReason.manualRefresh);
      check(result.candidates).equals(0);
      check(result.purged).equals(0);
      check(await db.chatsDao.getChat('local:fresh')).isNotNull();
    });

    test('an already-tombstoned chat is not a reconcile candidate', () async {
      await seedServerChat(db, id: 'tombstoned', deleted: true);
      final result = await reconcile.run(ReconcileReason.manualRefresh);
      check(result.candidates).equals(0);
    });
  });

  group('throttle (≤ once / 24h + manual override)', () {
    test('background reason is throttled to once per 24h', () async {
      await seedServerChat(db, id: 'a');
      server.seedChat(
        id: 'a',
        blob: blobFor('a'),
        createdAt: 50,
        updatedAt: 100,
      );

      // First background run executes + records last_full_reconcile_at.
      final first = await reconcile.run(ReconcileReason.background);
      check(first.ran).isTrue();
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(1_000_000);

      // A second background run < 24h later is skipped entirely.
      clock.now = 1_000_000 + 86399;
      final second = await reconcile.run(ReconcileReason.background);
      check(second.ran).isFalse();

      // Past 24h it runs again.
      clock.now = 1_000_000 + 86400;
      final third = await reconcile.run(ReconcileReason.background);
      check(third.ran).isTrue();
    });

    test('manualRefresh bypasses the throttle', () async {
      await reconcile.run(ReconcileReason.background); // sets the gate
      clock.now = 1_000_000 + 10; // well within 24h
      final manual = await reconcile.run(ReconcileReason.manualRefresh);
      check(manual.ran).isTrue();
    });

    test('an enumeration failure does NOT advance the throttle', () async {
      await seedServerChat(db, id: 'a');
      client.failChatListPages.add(1);

      final result = await reconcile.run(ReconcileReason.manualRefresh);
      check(result.ran).isFalse();
      // Gate untouched so the next trigger retries.
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
    });
  });

  group('safety valve against a token-expiry mass-delete', () {
    // 8 local server chats, none on the server list: above both the absolute
    // floor (5) and half the local set.
    final ids = List.generate(8, (i) => 'c$i');

    test('a bulk server delete purges once every sampled probe confirms it '
        'gone', () async {
      for (final id in ids) {
        await seedServerChat(db, id: id);
      }
      client.nullChatIds.addAll(ids.sublist(0, 4));
      // Open WebUI answers a normal user's missing chat with a NOT_FOUND 401.
      client.probe401GoneIds.addAll(ids.sublist(4));

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.aborted).isFalse();
      check(result.candidates).equals(8);
      check(result.purged).equals(8);
      for (final id in ids) {
        check(await db.chatsDao.getChat(id)).isNull();
      }
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(clock.now);
    });

    test('aborts (purges nothing) when a sampled chat is still on the '
        'server', () async {
      // Half are gone and half are still on the server, so any sample of
      // five out of eight meets at least one that still exists.
      for (final (index, id) in ids.indexed) {
        await seedServerChat(db, id: id);
        if (index < 4) {
          server.seedChat(
            id: id,
            blob: blobFor(id),
            createdAt: 50,
            updatedAt: 100,
          );
          client.hideFromListIds.add(id);
        } else {
          client.nullChatIds.add(id);
        }
      }

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.candidates).equals(8);
      check(result.purged).equals(0);
      for (final id in ids) {
        check(await db.chatsDao.getChat(id)).isNotNull();
      }
      // Abort does NOT advance the throttle (retried, not suppressed).
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
    });

    for (final status in [401, 403]) {
      test('aborts (purges nothing) when a sampled probe answers an auth '
          '$status', () async {
        final refusing = _AuthFailingProbeClient(server, statusCode: status);
        for (final id in ids) {
          await seedServerChat(db, id: id);
        }

        final result = await DeletionReconcile(
          client: refusing,
          db: db,
          locks: locks,
          clock: clock,
        ).run(ReconcileReason.manualRefresh);

        check(result.aborted).isTrue();
        check(result.purged).equals(0);
        check(refusing.probeChatExistsCalls).equals(1);
        for (final id in ids) {
          check(await db.chatsDao.getChat(id)).isNotNull();
        }
        check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
      });
    }

    test('aborts (purges nothing) when a sampled probe fails', () async {
      for (final id in ids) {
        await seedServerChat(db, id: id);
      }
      client.probeThrowIds.addAll(ids);

      final result = await reconcile.run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(await db.chatsDao.getChat('c0')).isNotNull();
      check(await db.syncMetaDao.getLastFullReconcileAt()).equals(0);
    });

    test(
      'a SMALL library is NOT blocked: a single genuinely-deleted chat is '
      'purged (regression — the fraction valve must not trip below the floor)',
      () async {
        // The user has one server chat; it was deleted on the server. Old bug:
        // 1 > 1*0.5 tripped the valve and the phantom row never purged.
        await seedServerChat(db, id: 'only');
        client.nullChatIds.add('only'); // probe -> gone

        final result = await reconcile.run(ReconcileReason.manualRefresh);
        check(result.aborted).isFalse();
        check(result.candidates).equals(1);
        check(result.purged).equals(1);
        check(await db.chatsDao.getChat('only')).isNull();
      },
    );
  });

  group('idempotence', () {
    test('a second reconcile after a purge is a no-op', () async {
      server.seedChat(
        id: 'keep',
        blob: blobFor('keep'),
        createdAt: 50,
        updatedAt: 100,
      );
      await seedServerChat(db, id: 'keep');
      await seedServerChat(db, id: 'gone');
      client.nullChatIds.add('gone');

      final first = await reconcile.run(ReconcileReason.manualRefresh);
      check(first.purged).equals(1);

      final second = await reconcile.run(ReconcileReason.manualRefresh);
      check(second.candidates).equals(0);
      check(second.purged).equals(0);
    });
  });
}
