import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show archiveConversation, deleteConversation, pinConversation;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pin_archive_sync.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor, Value;
import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _gone = "We could not find what you're looking for :/";
const _prohibited =
    'You do not have permission to access this resource. '
    'Please contact your administrator for assistance.';

final _away = DioException.connectionError(
  requestOptions: RequestOptions(path: '/api/v1/chats/heron'),
  reason: 'away',
);

/// Open WebUI refusing the changes of the chats in [terminalWriteIds], and
/// answering a read of one in [readRefusals] with a 401 in those words.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  final readRefusals = <String, String>{};

  /// Run while the server is asked to move a chat.
  void Function()? onMove;

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(String id, String? folderId) {
    onMove?.call();
    return moveRefused.contains(id)
        ? throw _refusal
        : super.moveChatToFolder(id, folderId);
  }

  /// Chats whose archive is refused, and nothing else.
  final archiveRefused = <String>{};

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) async {
    await onToggle?.call();
    if (archiveRefused.contains(id)) throw _refusal;
    final taken = await super.toggleArchive(id);
    onArchived?.call();
    return taken;
  }

  /// Run once the server took an archive.
  void Function()? onArchived;

  @override
  Future<bool> deleteChat(String id) async {
    await onToggle?.call();
    return super.deleteChat(id);
  }

  /// Chats whose move is refused, and nothing else.
  final moveRefused = <String>{};

  /// Thrown by a read while set.
  Object? readError;

  /// Chats whose pin is refused, and nothing else.
  final pinRefused = <String>{};

  /// Chats whose pin is taken, and refused to whoever reads it after.
  final pinReadRefused = <String>{};
  final _pinTaken = <String>{};

  /// A pin is answered with a 404: nothing was pinned.
  bool pinMissing = false;

  @override
  Future<bool> getChatPinned(String id) =>
      _pinTaken.contains(id) ? throw _refusal : super.getChatPinned(id);

  /// The status Open WebUI answers a save with while set.
  int? updateStatus;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) {
    final status = updateStatus;
    if (status == null) return super.updateChat(id, fullBlob);
    final request = RequestOptions(path: '/api/v1/chats/$id');
    throw DioException.badResponse(
      statusCode: status,
      requestOptions: request,
      response: Response<dynamic>(
        requestOptions: request,
        statusCode: status,
        data: {'detail': 'Not now, or not at all.'},
      ),
    );
  }

  /// Thrown for a new folder while set.
  Object? folderError;

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    if (folderError case final error?) throw error;
    return super.createFolder(
      name: name,
      parentId: parentId,
      data: data,
      meta: meta,
    );
  }

  /// What the read that waits answers with, when set: the chat as it was.
  Map<String, dynamic>? staleRead;

  /// While set, a read waits for it; [reading] says one does.
  Completer<void>? holdRead;
  Completer<void> reading = Completer<void>();

  static const _refusal = SyncTerminalException(
    statusCode: 401,
    message: 'refused',
  );

  /// Run while the server is asked to pin, archive or delete a chat.
  Future<void> Function()? onToggle;

  @override
  Future<Map<String, dynamic>?> togglePin(String id) async {
    await onToggle?.call();
    if (pinRefused.contains(id)) throw _refusal;
    if (pinReadRefused.contains(id)) _pinTaken.add(id);
    return pinMissing ? null : super.togglePin(id);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (readError case final error?) throw error;
    if (holdRead case final hold?) {
      if (!reading.isCompleted) reading.complete();
      await hold.future;
      if (staleRead case final stale?) {
        staleRead = null;
        return stale;
      }
    }
    final raw = await super.getChatRaw(id);
    final words = readRefusals[id];
    if (words == null) return raw;
    final request = RequestOptions(path: '/api/v1/chats/$id');
    throw DioException(
      requestOptions: request,
      response: Response<dynamic>(
        requestOptions: request,
        statusCode: 401,
        data: {'detail': words},
      ),
    );
  }
}

/// Says when what the server has of a chat's pin is stored.
final class _PinStored extends QueryInterceptor {
  void Function()? then;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runUpdate(statement, args);
    if (statement.startsWith('UPDATE "chats" SET "pinned"')) then?.call();
    return rows;
  }
}

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  /// Looks at the server as an answer is asked for.
  List<Object?> Function()? before;
  List<Object?>? found;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    found = before?.call();
    asked.add(chatId);
  }
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late _PinStored pinStored;
  late IdRemapper remapper;
  late _Clock clock;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late List<String?> toldOf;
  late PullSync pull;
  late Object session;
  late OutboxDrainer drainer;
  late ConversationLocks locks;
  late RefusedChatChanges refusals;

  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
      ..seedFolder('marsh');
    client = _Client(server);
    pinStored = _PinStored();
    db = AppDatabase(NativeDatabase.memory().interceptWith(pinStored));
    remapper = IdRemapper(db);
    clock = _Clock();
    answers = _Answers();
    told = [];
    toldOf = [];
    session = Object();
    locks = ConversationLocks();
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0.5),
      isOnline: () => true,
      completion: answers,
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: clock,
            remapper: remapper,
          ),
          refused: refusals = RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            session: () => session,
            tell: (refusal, settingsOf, title) {
              told.add((refusal, title));
              toldOf.add(settingsOf);
            },
          ),
        ),
      ],
    );
    for (final id in ['heron', 'egret']) {
      server.seedChat(
        id: id,
        blob: {
          'title': 'About the $id',
          'history': {
            'messages': {
              '$id-q': {
                'id': '$id-q',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'Where does it nest?',
                'timestamp': 1,
              },
            },
            'currentId': '$id-q',
          },
        },
        createdAt: 1,
        updatedAt: 2,
      );
    }
    await pull.run();
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Future<ChatRow?> chat([String id = 'heron']) => db.chatsDao.getChat(id);
  Future<List<String>> queued() async => [
    for (final op in await db.select(db.outboxOps).get())
      '${op.kind} ${op.status}',
  ];
  Future<void> change({
    String id = 'heron',
    Value<String> title = const Value.absent(),
    Value<bool> pinned = const Value.absent(),
    Value<bool> archived = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
  }) => db.chatsDao.updateEnvelopeWithOutbox(
    id,
    title: title,
    pinned: pinned,
    archived: archived,
    folderId: folderId,
    enqueue: true,
  );

  /// A rename that goes with a setting of the chat's own, so with the chat.
  Future<void> rename() async {
    await change(title: const Value('Nests'));
    await db.chatsDao.patchChatParamsWithOutbox(
      'heron',
      set: const {'seed': 3},
      updatedAt: 2,
    );
  }

  Future<void> writes(String text) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: 'heron-new',
          chatId: 'heron',
          role: 'user',
          content: text,
          payload: '{"childrenIds":[]}',
          createdAt: 3,
          orderIndex: 1,
          dirty: const Value(true),
        ),
      );

  Future<void> ask() => db.outboxDao.enqueue(
    kind: OutboxKind.requestCompletion,
    chatId: 'heron',
    payload: {'assistantMessageId': 'heron-a', 'model': 'm', 'toolIds': []},
  );
  Future<void> pulls() => pull.run().then((_) {});
  Future<void> syncPlaces({PullFetchMemo? memo}) async {
    await pull.pullChat('old');
    await syncServerPinsAndArchives(
      client: client,
      db: db,
      locks: locks,
      accountId: FakeOpenWebUiServer.userId,
      generation: locks.generation,
      memo: memo,
    );
  }

  group('a change of the title, folder, pin or archive alone', () {
    // Its messages would date it, and it would move up in every list.
    test('goes without the chat, and leaves its date', () async {
      final sent = <Map<String, dynamic>>[];
      client.onUpdateChat = (_, blob) => sent.add(blob);
      await change(
        title: const Value('Nests'),
        pinned: const Value(true),
      );
      await drainer.drain();

      check(sent).deepEquals([
        {'title': 'Nests'},
      ]);
      final there = server.getChatById('heron')!;
      check(there['updated_at']).equals(2);
      check(there['title']).equals('Nests');
      check(there['pinned']).equals(true);
      check(await chat()).isNotNull()
        ..has((c) => c.dirty, 'dirty').isFalse()
        ..has((c) => c.pinned, 'pinned').isTrue();
      check(await queued()).isEmpty();
    });

    test('archived, the chat leaves its folder, as on the server', () async {
      await change(folderId: const Value('marsh'));
      await drainer.drain();
      await change(archived: const Value(true));
      await drainer.drain();

      check(server.getChatById('heron')!['folder_id']).isNull();
      check((await chat())!.folderId).isNull();
    });

    for (final (what, title) in [
      ('', const Value<String>.absent()),
      (' and renamed', const Value('Nests')),
    ]) {
      test('archived$what, it leaves its folder though the look at it after '
          'fails', () async {
        await change(folderId: const Value('marsh'));
        await drainer.drain();
        await change(title: title, archived: const Value(true));
        client.onArchived = () => client.readError = _away;
        await drainer.drain();
        check(await queued()).deepEquals(['updateChat pending']);
        client.readError = null;
        clock.now += 3600;
        await drainer.drain();

        check(await queued()).isEmpty();
        check(server.getChatById('heron')!['archived']).equals(true);
        check((await chat())!.folderId).isNull();
      });
    }

    test('an archive waits while the server does not find the chat', () async {
      client.nullChatIds.add('heron');
      await change(archived: const Value(true));
      await drainer.drain();
      check(await queued()).deepEquals(['updateChat pending']);

      client.nullChatIds.clear();
      clock.now += 3600;
      await drainer.drain();
      check(await queued()).isEmpty();
      check(server.getChatById('heron')!['archived']).equals(true);
    });

    test('an archive that waits has no pull read the archived list', () async {
      server.seedChat(
        id: 'old',
        blob: {'title': 'Old'},
        createdAt: 1,
        updatedAt: 2,
        archived: true,
      );
      await syncPlaces();
      final before = client.archivedListPageRequests;
      check((await chat('old'))?.archived).equals(true);
      await change(archived: const Value(true));
      await change(id: 'old', archived: const Value(false));
      await syncPlaces();
      check(client.archivedListPageRequests).equals(before);

      await change(id: 'egret', archived: const Value(true));
      await syncPlaces();
      check(client.archivedListPageRequests).equals(before);
      check((await chat())!.archived).isTrue();
    });

    test('nor does an archived chat whose delete waits', () async {
      server.seedChat(
        id: 'old',
        blob: {'title': 'Old'},
        createdAt: 1,
        updatedAt: 2,
        archived: true,
      );
      await syncPlaces();
      final before = client.archivedListPageRequests;
      await db.chatsDao.tombstoneKeepingRest('old');
      await syncPlaces();
      check(client.archivedListPageRequests).equals(before);
    });

    for (final (elsewhere, id, archived) in [
      ('archived', 'egret', true),
      ('brought back', 'old', false),
    ]) {
      test('an archive refused with the whole chat, which stays here, hides no '
          'other $elsewhere elsewhere', () async {
        server.seedChat(
          id: 'old',
          blob: {'title': 'Old'},
          createdAt: 1,
          updatedAt: 2,
          archived: true,
        );
        final memo = PullFetchMemo();
        await syncPlaces(memo: memo);
        await rename();
        await change(archived: const Value(true));
        client.terminalWriteIds.add('heron');
        await drainer.drain();
        check(await queued()).deepEquals(['updateChat failed']);
        await syncPlaces(memo: memo);
        final before = client.archivedListPageRequests;
        await syncPlaces(memo: memo);
        check(client.archivedListPageRequests).equals(before);

        server.toggleArchive(id);
        await syncPlaces(memo: memo);
        check((await chat(id))!.archived).equals(archived);
        check((await chat())!.archived).isTrue();
      });
    }

    test('a refused title goes back, unless the chat was renamed '
        'again', () async {
      for (final again in [false, true]) {
        told.clear();
        client.terminalWriteIds.add('heron');
        final hold = client.holdRead = Completer<void>();
        client.reading = Completer<void>();
        await change(title: const Value('Nests'));
        final drained = drainer.drain();
        await client.reading.future;
        client.terminalWriteIds.clear();
        if (again) await change(title: const Value('Eggs'));
        client.holdRead = null;
        hold.complete();
        await drained;

        check((await chat())!.title).equals(again ? 'Eggs' : 'About the heron');
        check(server.getChatById('heron')!['title'])
            .equals(again ? 'Eggs' : 'About the heron');
        check(told).deepEquals([(ChatRefusal.changed, again ? 'Eggs' : 'Nests')]);
        check(await queued()).isEmpty();
      }
    });

    test('a refusal looked into puts nothing back over what was changed on '
        'the server from here meanwhile', () async {
      client.terminalWriteIds.add('heron');
      final hold = client.holdRead = Completer<void>();
      await change(title: const Value('Nests'));
      final drained = drainer.drain();
      await client.reading.future;
      // Read already, and answered once this is stored.
      client.staleRead = server.getChatById('heron');
      await locks.runTurnWrite('heron', () async {
        server
          ..updateChat('heron', {'title': 'Eggs'})
          ..toggleArchive('heron');
        await db.chatsDao.updateServerGeneratedTitle(
          'heron',
          'Eggs',
          renamedHere: true,
        );
        db.chatsDao.noteTitleWritten('heron', 'Eggs');
        await db.chatsDao.updateEnvelope('heron', archived: const Value(true));
      });
      client.holdRead = null;
      hold.complete();
      await drained;

      check(await chat()).isNotNull()
        ..has((c) => c.title, 'title').equals('Eggs')
        ..has((c) => c.archived, 'archived').isTrue();
    });

    for (final (status, final_) in [
      (400, true),
      (422, true),
      (408, false),
      (429, false),
      (500, false),
    ]) {
      test('a $status ${final_ ? 'is a no' : 'is asked again'}', () async {
        client.updateStatus = status;
        await change(title: const Value('Nests'));
        await drainer.drain();
        check((await chat())!.title)
            .equals(final_ ? 'About the heron' : 'Nests');
        check(told).length.equals(final_ ? 1 : 0);

        client.updateStatus = null;
        clock.now += 3600;
        await drainer.drain();
        check(server.getChatById('heron')!['title'])
            .equals(final_ ? 'About the heron' : 'Nests');
        check(await queued()).isEmpty();
      });
    }

    test('a message written while a pin is sent is sent after it', () async {
      client.onToggle = () => locks.runTurnWrite('heron', () async {
        client.onToggle = null;
        await writes('And in spring?');
        await db.outboxDao.enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'heron',
        );
      });
      await change(pinned: const Value(true));
      await drainer.drain();

      final there = server.getChatById('heron')!;
      check(there['pinned']).equals(true);
      check(((there['chat'] as Map)['history'] as Map)['messages'] as Map)
          .containsKey('heron-new');
      check((await chat())!.dirty).isFalse();
      check(await queued()).isEmpty();
    });

    // Written while the push that holds the chat's lock is out.
    test('a pin undone while it is sent ends undone, and is never shown as '
        'pinned again', () async {
      final held = Completer<void>(), out = Completer<void>();
      client.onToggle = () {
        if (out.isCompleted) return Future.value();
        out.complete();
        return held.future;
      };
      await change(pinned: const Value(true));
      final drained = drainer.drain();
      await out.future;
      await change(pinned: const Value(false));
      final shown = <bool>[];
      final rows =
          (db.select(db.chats)..where((t) => t.id.equals('heron')))
              .watchSingle()
              .listen((row) => shown.add(row.pinned));
      held.complete();
      await drained;
      await pumpEventQueue();
      await rows.cancel();

      check(server.getChatById('heron')!['pinned']).equals(false);
      check(shown).not((it) => it.contains(true));
      check(told).isEmpty();
      check(await queued()).isEmpty();
    });
  });

  group('the server still shows the chat', () {
    setUp(() => client.terminalWriteIds.add('heron'));

    // The whole row: its models, settings and branch too.
    test('a refused change stays here as it is and is told once', () async {
      await rename();
      final before = await chat();

      await drainer.drain();
      for (var i = 0; i < 3; i++) {
        clock.now += 3600;
        await pulls();
        await drainer.drain();
      }

      check(await chat()).equals(before);
      check(told).deepEquals([(ChatRefusal.changed, 'Nests')]);
      check(toldOf).deepEquals(['heron']);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    test('the next change takes it along, before what waits behind '
        'it', () async {
      await rename();
      await drainer.drain();
      await writes('And in spring?');
      await ask();
      await drainer.drain();
      check(answers.asked).isEmpty();
      client.terminalWriteIds.clear();

      await change(archived: const Value(true));
      answers.before = () =>
          (((server.getChatById('heron')!['chat'] as Map)['history']
                      as Map)['messages']
                  as Map)
              .keys
              .toList();
      await drainer.drain();

      final sent = server.getChatById('heron')!;
      check(sent['title']).equals('Nests');
      check(sent['archived']).equals(true);
      check(answers.asked).deepEquals(['heron']);
      check(answers.found!).contains('heron-new');
      check(await queued()).isEmpty();
      check(told).length.equals(1);
    });

    test('an answer behind it still waits while the next change takes it '
        'along', () async {
      await rename();
      await drainer.drain();
      await ask();
      await change(archived: const Value(true));

      final sent = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: clock.now,
        busyChatIds: {},
      );

      check(sent!.kind).equals(OutboxKind.updateChat.name);
      final ops = await db.outboxDao.chatQueueWithCompletions('heron');
      check(answerStates(ops, isOnline: true)).deepEquals({
        'heron': {'heron-a': AnswerState.waiting},
      });
      check(queuedCompletionDisplaysOf(ops, isOnline: true)['heron-a'])
          .isNotNull()
        ..has((shown) => shown.showsFailed, 'showsFailed').isFalse()
        ..has((shown) => shown.lastError, 'lastError').isNull();
    });

    /// Runs [meanwhile] while the server is asked about a refused rename.
    /// The look after the first waits for [then], when given.
    Future<void> whileAsked(
      Future<void> Function() meanwhile, {
      Completer<void>? then,
    }) async {
      final hold = client.holdRead = Completer<void>();
      await rename();
      final drained = drainer.drain();
      await client.reading.future;
      await meanwhile();
      client.holdRead = then;
      hold.complete();
      await drained;
    }

    test('a chat deleted while the server is asked stays deleted', () async {
      await whileAsked(() async {
        await db.chatsDao.tombstoneWithOutbox('heron');
        client.terminalWriteIds.clear();
      });

      check(await chat()).isNull();
      check(server.getChatById('heron')).isNull();
      check(told).isEmpty();
    });

    for (final again in [false, true]) {
      test('a message written while the server is asked has the refused change '
          'tried once more${again ? ', and no more than that' : ''}', () async {
        await whileAsked(() async {
          await writes('And in spring?');
          await db.outboxDao.enqueue(
            kind: OutboxKind.updateChat,
            chatId: 'heron',
          );
          await ask();
          if (!again) client.terminalWriteIds.clear();
        });

        check(client.updateChatCalls).equals(2);
        check(answers.asked).deepEquals([if (!again) 'heron']);
        check(await queued()).deepEquals([
          if (again) ...['updateChat failed', 'requestCompletion pending'],
        ]);
        check((await chat())!.title).equals('Nests');
        if (!again) {
          check(server.getChatById('heron')!['title']).equals('Nests');
        }
      });
    }

    test('nor does what it is told by a second look', () async {
      final second = Completer<void>();
      Future<void>? looking;
      await whileAsked(() async {
        db.chatsDao.noteEnvelopeChanged('heron');
        client.reading = Completer<void>();
        looking = client.reading.future.then((_) {
          client.readRefusals['heron'] = _gone;
          session = Object();
          second.complete();
        });
      }, then: second);
      await looking;

      check(told).isEmpty();
      check(await queued()).deepEquals(['updateChat pending']);
    });

    test('what one session is told settles nothing for the next', () async {
      await whileAsked(() async => session = Object());

      check(told).isEmpty();
      check(await queued()).deepEquals(['updateChat pending']);
    });
  });

  test('a pin refused once the server took the messages holds up no reply, '
      'and the next pull has the server\'s', () async {
    client.pinRefused.add('heron');
    await change(pinned: const Value(true));
    await writes('And in spring?');
    await ask();

    await drainer.drain();
    await pulls();
    await drainer.drain();

    check(answers.asked).deepEquals(['heron']);
    check((await chat())!.pinned).isFalse();
    check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
    check(toldOf).deepEquals([null]);
    check(await queued()).isEmpty();
  });

  test('a pin refused once the server took the settings sent with it is told as '
      'none of theirs', () async {
    client.pinRefused.add('heron');
    await change(pinned: const Value(true));
    await db.chatsDao.patchChatParamsWithOutbox(
      'heron',
      set: const {'seed': 3},
      updatedAt: 2,
    );
    await drainer.drain();

    final params = (server.getChatById('heron')!['chat'] as Map)['params'];
    check((params as Map)['seed']).equals(3);
    check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
    check(toldOf).deepEquals([null]);
  });

  for (final sameSession in [true, false]) {
    test('a change of a chat found gone by the read before it is told '
        '${sameSession ? 'once' : 'to no other session'}', () async {
      await (db.update(db.chats)..where((t) => t.id.equals('heron'))).write(
        const ChatsCompanion(serverUpdatedAt: Value(null)),
      );
      client.readRefusals['heron'] = _gone;
      await db.chatsDao.patchChatParamsWithOutbox(
        'heron',
        set: const {'seed': 3},
        updatedAt: 2,
      );
      final hold = client.holdRead = Completer<void>();
      final drained = drainer.drain();
      await client.reading.future;
      if (!sameSession) session = Object();
      hold.complete();
      await drained;

      check(client.updateChatCalls).equals(0);
      check(told)
          .deepEquals([if (sameSession) (ChatRefusal.gone, 'About the heron')]);
      check(await queued())
          .deepEquals(['updateChat ${sameSession ? 'failed' : 'pending'}']);
    });
  }

  test('a pin the server took is not told as refused when it cannot be read '
      'after', () async {
    client.pinReadRefused.add('heron');
    await change(pinned: const Value(true));

    await drainer.drain();

    check(server.getChatById('heron')!['pinned']).equals(true);
    check((await chat())!.pinned).isTrue();
    check(told).isEmpty();
    check(await queued()).isEmpty();
  });

  test('a pin the server answers with a 404 is not taken for one it '
      'took', () async {
    client
      ..pinMissing = true
      ..pinReadRefused.add('heron');
    await change(pinned: const Value(true));

    await drainer.drain();

    check((await chat())!.pinned).isFalse();
    check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
  });

  test('a chat goes into a folder made while the server is asked for the '
      'chat', () async {
    final hold = client.holdRead = Completer<void>();
    await db.foldersDao.upsertFolderWithOutbox(
      id: 'local:reeds',
      name: 'Reeds',
      createIfAbsent: true,
    );
    await change(folderId: const Value('local:reeds'));
    final made = db.foldersDao.watchFolders().firstWhere(
      (folders) =>
          folders.any((f) => f.name == 'Reeds' && f.id != 'local:reeds'),
    );
    final drained = drainer.drain();
    await client.reading.future;
    await made;
    client.holdRead = null;
    hold.complete();
    await drained;

    final reeds = server.getFolders().singleWhere((f) => f['name'] == 'Reeds');
    check(server.getChatById('heron')!['folder_id']).equals(reeds['id']);
    check(await queued()).isEmpty();
  });

  test('a refused pin waits when the session changes as it is put '
      'back', () async {
    client.pinRefused.add('heron');
    await change(pinned: const Value(true));
    pinStored.then = () => session = Object();

    await drainer.drain();

    check(told).isEmpty();
    check((await chat())!.pinned).isTrue();
    check(await queued()).deepEquals(['updateChat pending']);
  });

  test('a refused pin is put back at once, also with a newer change '
      'behind it', () async {
    client.pinRefused.add('heron');
    final hold = client.holdRead = Completer<void>();
    await change(pinned: const Value(true));
    final drained = drainer.drain();
    await client.reading.future;
    await change(title: const Value('Nests'));
    client.holdRead = null;
    hold.complete();
    await drained;

    check((await chat())!.pinned).isFalse();
    check((await chat())!.title).equals('Nests');
  });

  test('a pin made anew while its refusal is looked into stands', () async {
    client.pinRefused.add('heron');
    final hold = client.holdRead = Completer<void>();
    await change(pinned: const Value(true));
    final drained = drainer.drain();
    await client.reading.future;
    client.pinRefused.clear();
    await change(pinned: const Value(false));
    await change(pinned: const Value(true));
    client.holdRead = null;
    hold.complete();
    await drained;

    check((await chat())!.pinned).isTrue();
    check(server.getChatById('heron')!['pinned']).equals(true);
  });

  for (final (what, error) in <(String, Object)>[
    (
      'for good',
      const SyncTerminalException(statusCode: 403, message: 'refused'),
    ),
    (
      'as one there already',
      DioException.badResponse(
        statusCode: 400,
        requestOptions: RequestOptions(path: '/api/v1/folders/'),
        response: Response(
          requestOptions: RequestOptions(path: '/api/v1/folders/'),
          statusCode: 400,
        ),
      ),
    ),
  ]) {
    test('a chat that is gone is told so though its new folder is refused '
        '$what', () async {
      client
        ..folderError = error
        ..terminalWriteIds.add('heron')
        ..readRefusals['heron'] = _gone;
      await db.foldersDao.upsertFolderWithOutbox(
        id: 'local:reeds',
        name: 'Reeds',
        createIfAbsent: true,
      );
      await writes('And in spring?');
      await change(folderId: const Value('local:reeds'));
      await ask();

      for (var i = 0; i < 3; i++) {
        await drainer.drain();
        clock.now += 3600;
      }

      check(told).deepEquals([(ChatRefusal.gone, 'About the heron')]);
      check(await queued()).deepEquals([
        'folderUpsert ${what == 'for good' ? 'failed' : 'pending'}',
        'updateChat failed',
        'requestCompletion pending',
      ]);
      check(await db.messagesDao.getForChat('heron')).length.equals(2);
    });
  }

  for (final piece in ['pin', 'archive', 'move']) {
    test('a refused $piece keeps no other part of the update from the server, '
        'and what the server took is no longer unsent', () async {
      final refuses = switch (piece) {
        'pin' => client.pinRefused,
        'archive' => client.archiveRefused,
        _ => client.moveRefused,
      };
      refuses.add('heron');
      await change(
        pinned: const Value(true),
        archived: const Value(true),
        folderId: const Value('marsh'),
      );
      await writes('And in spring?');

      await drainer.drain();

      final sent = server.getChatById('heron')!;
      check(sent['archived']).equals(piece != 'archive');
      check(sent['pinned']).equals(piece != 'pin');
      // An archive takes the chat out of its folder.
      check(sent['folder_id']).equals(piece == 'archive' ? 'marsh' : null);
      check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
      check((await db.messagesDao.getForChat('heron')).any((m) => m.dirty))
          .isFalse();

      // At once: a pull looks at the chat again only for a newer date.
      check(await chat()).isNotNull()
        ..has((c) => c.pinned, 'pinned').equals(piece != 'pin')
        ..has(
          (c) => c.folderId,
          'folderId',
        ).equals(piece == 'archive' ? 'marsh' : null)
        ..has((c) => c.archived, 'archived').equals(piece != 'archive');
      check(await queued()).isEmpty();
    });
  }

  test('a change that waits because Tailscale is not there goes once it '
      'is', () async {
    client.terminalWriteIds.add('heron');
    client.readError = DioException(
      requestOptions: RequestOptions(path: '/api/v1/chats/heron'),
      error: const TailscaleRouteRefused(TailscaleRefusalReason.needsLogin),
    );
    await change(title: const Value('Nests'));
    await drainer.drain();
    check(await queued()).deepEquals(['updateChat pending']);

    client
      ..terminalWriteIds.clear()
      ..readError = null;
    await drainer.onTailscaleReady();
    check(server.getChatById('heron')!['title']).equals('Nests');
  });

  test('a refused move is not told once another session is in use', () async {
    await change(folderId: const Value('drained'));
    client.onMove = () => session = Object();

    await drainer.drain();

    check((await chat())!.folderId).isNull();
    check(told).isEmpty();
  });

  test('a move into a folder that takes none is put back and told', () async {
    await change(folderId: const Value('drained'));

    await drainer.drain();

    check((await chat())!.folderId).isNull();
    check(told).deepEquals([(ChatRefusal.moved, 'About the heron')]);
    check(await queued()).isEmpty();
  });

  group('the server says the chat is gone', () {
    setUp(() {
      client.terminalWriteIds.add('heron');
      client.readRefusals['heron'] = _gone;
    });

    test('a refused change says so and removes nothing', () async {
      await writes('And in spring?');
      await change(title: const Value('Nests'));

      await drainer.drain();

      check(await db.messagesDao.getForChat('heron')).length.equals(2);
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    /// The full pass finds the chat gone, and lets it go.
    Future<void> letGo() async {
      client
        ..hideFromListIds.add('heron')
        ..probe401GoneIds.add('heron');
      await DeletionReconcile(
        client: client,
        db: db,
        locks: locks,
        clock: clock,
        onChangeLost: (_, title) => told.add((ChatRefusal.gone, title)),
      ).run(ReconcileReason.manualRefresh);
    }

    test('a refused change is told once when the full pass lets the chat go '
        'before it is settled', () async {
      final hold = client.holdRead = Completer<void>();
      await change(title: const Value('Nests'));
      final drained = drainer.drain();
      await client.reading.future;
      await letGo();
      client.holdRead = null;
      hold.complete();
      await drained;

      check(await chat()).isNull();
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
    });

    test('and when it does after, with the change not set aside yet', () async {
      await change(title: const Value('Nests'));
      final op = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: clock.now,
        busyChatIds: {},
      );
      await check(refusals.settle(op!, _Client._refusal)).throws();
      await letGo();

      check(await chat()).isNull();
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
    });
  });

  test('a refused change is work that waits only once a newer one stands '
      'behind it', () async {
    Future<bool> waits() => db.outboxDao.watchWaitingToBeSent().first;
    client.terminalWriteIds.add('heron');
    await rename();
    await drainer.drain();
    await ask();
    check(await waits()).isFalse();

    await writes('And in spring?');
    await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: 'heron');
    check(await waits()).isTrue();

    // Behind something else that only a Retry moves, neither goes.
    await db
        .into(db.outboxOps)
        .insert(
          OutboxOpsCompanion.insert(
            seq: const Value(0),
            kind: OutboxKind.createChat.name,
            chatId: const Value('heron'),
            status: const Value(OutboxStatus.failed),
          ),
        );
    final before = await queued();
    check(await waits()).isFalse();
    await drainer.drain();
    check(await queued()).deepEquals(before);
  });

  for (final ended in [false, true]) {
    test('in the app a change lost with its chat is '
        '${ended ? 'not said to the next session' : 'said'}', () {
      onFakeTime(() async {
        await change(title: const Value('Nests'));
        client
          ..hideFromListIds.add('heron')
          ..probe401GoneIds.add('heron');
        final said = <(ChatRefusal, String)>[];
        var inUse = Object();
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            isAuthenticatedProvider2.overrideWithValue(true),
            reviewerModeProvider.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            syncApiClientProvider.overrideWithValue(client),
            // The change waits.
            isOnlineProvider.overrideWithValue(false),
            openWebUiAuthSessionEpochProvider.overrideWith((ref) => inUse),
            hostChatChangeRefusedProvider.overrideWithValue(
              (refusal, _, title) => said.add((refusal, title)),
            ),
          ],
        );
        try {
          container.listen(syncEngineProvider, (_, _) {});
          final sync = container.read(syncEngineProvider.notifier);
          final done = sync.reconcileNow();
          if (ended) {
            inUse = Object();
            container.invalidate(openWebUiAuthSessionEpochProvider);
          }
          await done;
          await Future<void>.delayed(const Duration(seconds: 5));

          if (!ended) check(await chat()).isNull();
          check(said).deepEquals([if (!ended) (ChatRefusal.gone, 'Nests')]);
        } finally {
          container.dispose();
          await Future<void>.delayed(Duration.zero);
        }
      });
    });
  }

  test('in the app a refused move is said, and an open folder shows '
      'it', () {
    onFakeTime(() async {
      await change(folderId: const Value('drained'));
      final said = <(ChatRefusal, String)>[];
      Conversation annotated(ChatStorageKind storage, String title) =>
          withChatStorageProvenance(
            Conversation(
              id: 'heron',
              title: title,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
            storage,
          );
      final onDevice = annotated(ChatStorageKind.directLocal, 'Kept here');
      late final ActiveConversationNotifier open;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          hostChatChangeRefusedProvider.overrideWithValue((refusal, _, title) {
            said.add((refusal, title));
            // Opened while the refused chat's row is read.
            open.set(onDevice);
          }),
        ],
      );
      open = container.read(activeConversationProvider.notifier)
        ..set(annotated(ChatStorageKind.openWebUi, 'About the heron'));
      try {
        final folder = folderConversationSummariesProvider('drained');
        container
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(folder, (_, _) {});
        check(await container.read(folder.future)).length.equals(1);
        await container.read(syncEngineProvider.notifier).drainNow();
        await Future<void>.delayed(const Duration(seconds: 5));

        check(said).deepEquals([(ChatRefusal.moved, 'About the heron')]);
        check((await chat())!.folderId).isNull();
        check(await container.read(folder.future)).isEmpty();
        // Another chat of the same id, which is not the refused one.
        check(container.read(activeConversationProvider)).equals(onDevice);
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }
    });
  });

  // What the open chat shows, before, with the change, and once refused. An
  // archived chat is closed, and not opened again.
  for (final (what, change, flag, opened)
      in <
        (
          String,
          Future<void> Function(ProviderContainer),
          bool Function(Conversation),
          (bool?, bool?, bool?),
        )
      >[
        (
          'a pin',
          (container) => pinConversation(container, 'heron', true),
          (chat) => chat.pinned,
          (false, true, false),
        ),
        (
          'an archive',
          (container) => archiveConversation(container, 'heron', true),
          (chat) => chat.archived,
          (false, null, null),
        ),
        (
          'a delete',
          (container) => deleteConversation(container, 'heron'),
          (chat) => false,
          (false, null, null),
        ),
      ]) {
    test('in the app $what shows at once in the list and the open chat, and '
        'refused it goes back', () async {
      client
        ..pinRefused.add('heron')
        ..archiveRefused.add('heron')
        ..terminalWriteIds.add('heron');
      final hold = Completer<void>();
      client.onToggle = () => hold.future;
      final said = <(ChatRefusal, String)>[];
      final direct = AppDatabase(NativeDatabase.memory());
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://owui.example',
        ),
        workerManager: WorkerManager(),
      );
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          directLocalDatabaseProvider.overrideWithValue(direct),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(
            User(
              id: (await chat())!.userId ?? 'ash',
              username: 'ash',
              email: 'ash@example.test',
              role: 'user',
            ),
          ),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          hostChatChangeRefusedProvider.overrideWithValue(
            (refusal, _, title) => said.add((refusal, title)),
          ),
        ],
      );
      try {
        container
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(conversationsProvider, (_, _) {});
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              await container.read(loadConversationProvider('heron').future),
            );
        // Archived or deleted, it has left the list.
        (bool, bool?) shown() {
          final open = container.read(activeConversationProvider);
          final listed = container
              .read(conversationsProvider)
              .requireValue
              .where((chat) => chat.id == 'heron')
              .firstOrNull;
          return (
            listed == null || flag(listed),
            open == null ? null : flag(open),
          );
        }

        check(shown()).equals((false, opened.$1));

        await change(container);
        check(shown()).equals((true, opened.$2));
        check(said).isEmpty();

        final back = Completer<void>();
        void look() {
          if (shown() == (false, opened.$3) && !back.isCompleted) {
            back.complete();
          }
        }

        container
          ..listen(conversationsProvider, (_, _) => look())
          ..listen(activeConversationProvider, (_, _) => look());
        hold.complete();
        await back.future;
        final refused = what == 'a delete'
            ? ChatRefusal.deleted
            : ChatRefusal.changed;
        check(said).deepEquals([(refused, 'About the heron')]);
      } finally {
        container.dispose();
        api.dispose();
        await direct.close();
      }
    });
  }

  // An account waiting for approval is refused in the same words as a person
  // without the right; a server that cannot find a chat for a moment, or a
  // proxy, answers 404.
  for (final (why, set) in <(String, void Function(_Client))>[
    ('refuses the read too', (c) => c.readRefusals['heron'] = _prohibited),
    ('ended the session', (c) => c.readRefusals['heron'] = 'Invalid token'),
    ('answers with a 404', (c) => c.nullChatIds.add('heron')),
    ('does not answer', (c) => c.failChatIds.add('heron')),
  ]) {
    test('a change waits when the server $why, asks once a try, and holds up '
        'no other chat', () async {
      client.terminalWriteIds.add('heron');
      set(client);
      await change(title: const Value('Nests'));
      await change(id: 'egret', title: const Value('White ones'));
      client.chatFetchStarts.clear();

      await drainer.drain();
      await drainer.drain();

      check((await chat())!.title).equals('Nests');
      check(told).isEmpty();
      check(client.chatFetchStarts).deepEquals(['heron']);
      check(await queued()).deepEquals(['updateChat pending']);
      check((server.getChatById('egret')!)['title']).equals('White ones');

      client
        ..terminalWriteIds.clear()
        ..readRefusals.clear()
        ..nullChatIds.clear()
        ..failChatIds.clear();
      clock.now += 3600;
      await drainer.drain();
      check((server.getChatById('heron')!)['title']).equals('Nests');
      check(await queued()).isEmpty();
    });
  }
}
