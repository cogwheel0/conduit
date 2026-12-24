import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _gone = "We could not find what you're looking for :/";
const _prohibited =
    'You do not have permission to access this resource. '
    'Please contact your administrator for assistance.';

/// Open WebUI refusing the changes of the chats in [terminalWriteIds], and
/// answering a read of one in [readRefusals] with a 401 in those words.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  final readRefusals = <String, String>{};

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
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

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => asked.add(chatId);
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late IdRemapper remapper;
  late _Clock clock;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late List<String> purged;
  late OutboxDrainer drainer;

  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
      ..seedFolder('marsh');
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    clock = _Clock();
    answers = _Answers();
    told = [];
    purged = [];
    final locks = ConversationLocks();
    final pull = PullSync(
      client: client,
      db: db,
      locks: locks,
      remapper: remapper,
    );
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
          refused: RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            onPurged: purged.add,
            tell: (refusal, title) => told.add((refusal, title)),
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

  group('the server still shows the chat', () {
    test('what was changed goes back, and is told once', () async {
      client.terminalWriteIds.add('heron');
      await change(title: const Value('Nests'), pinned: const Value(true));

      await drainer.drain();

      check(await chat()).isNotNull()
        ..has((c) => c.title, 'title').equals('About the heron')
        ..has((c) => c.pinned, 'pinned').isFalse()
        ..has((c) => c.dirty, 'dirty').isFalse();
      check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
      check(await queued()).isEmpty();
      clock.now += 3600;
      await drainer.drain();
      check(told).length.equals(1);
    });

    test('a refused move is told as one', () async {
      client.terminalWriteIds.add('heron');
      await change(folderId: const Value('marsh'));

      await drainer.drain();

      check((await chat())!.folderId).isNull();
      check(told.single.$1).equals(ChatRefusal.moved);
    });

    test('a move into a folder that takes none is told too', () async {
      await change(folderId: const Value('drained'));

      await drainer.drain();

      check((await chat())!.folderId).isNull();
      check(told).deepEquals([(ChatRefusal.moved, 'About the heron')]);
      check(await queued()).isEmpty();
    });

    test('a deleted chat comes back with its messages', () async {
      client.terminalWriteIds.add('heron');
      await db.chatsDao.tombstoneWithOutbox('heron');

      await drainer.drain();

      check((await chat())!.deleted).isFalse();
      check(await db.messagesDao.getForChat('heron')).length.equals(1);
      check(told).deepEquals([(ChatRefusal.deleted, 'About the heron')]);
      check(await queued()).isEmpty();
    });

    test('a message written here stays, and goes once the server takes '
        'it', () async {
      client.terminalWriteIds.add('heron');
      await writes('And in spring?');
      await change(title: const Value('Nests'));

      await drainer.drain();

      check((await chat())!.title).equals('About the heron');
      check((await db.messagesDao.getForChat('heron')).map((m) => m.content))
          .contains('And in spring?');
      check(await queued()).deepEquals(['updateChat pending']);

      // Refused again it says nothing new.
      for (var i = 0; i < 3; i++) {
        clock.now += 3600;
        await drainer.drain();
      }
      check(told).length.equals(1);

      client.terminalWriteIds.clear();
      clock.now += 3600;
      await drainer.drain();
      check(await queued()).isEmpty();
      final sent = server.getChatById('heron')!['chat'] as Map;
      check(((sent['history'] as Map)['messages'] as Map).keys)
          .contains('heron-new');
    });

    test('changes that waited behind a refused one ask no second time, and '
        'what follows goes', () async {
      client.terminalWriteIds.add('heron');
      await change(archived: const Value(true));
      final [parked] = await db.select(db.outboxOps).get();
      await db.outboxDao.markParked(
        parked.seq,
        error: 'SyncTerminalException(401): updateChat heron forbidden',
      );
      await change(title: const Value('Nests'));
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'heron',
        payload: {'assistantMessageId': 'heron-a', 'model': 'm', 'toolIds': []},
      );
      client.chatFetchStarts.clear();

      await drainer.drain();

      check(client.chatFetchStarts).deepEquals(['heron']);
      check(await chat()).isNotNull()
        ..has((c) => c.title, 'title').equals('About the heron')
        ..has((c) => c.archived, 'archived').isFalse();
      check(told).length.equals(1);
      check(answers.asked).deepEquals(['heron']);
      check(await queued()).isEmpty();
    });
  });

  group('the server says the chat is gone', () {
    setUp(() {
      client.terminalWriteIds.add('heron');
      client.readRefusals['heron'] = _gone;
    });

    test('it goes here too, and is told once', () async {
      await change(title: const Value('Nests'));

      await drainer.drain();

      check(await chat()).isNull();
      check(purged).deepEquals(['heron']);
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
      check(await queued()).isEmpty();
    });

    test('it stays while it holds a message never sent', () async {
      await writes('And in spring?');
      await change(title: const Value('Nests'));

      await drainer.drain();
      await drainer.onConnectivityRegained();

      check(await chat()).isNotNull();
      check(purged).isEmpty();
      check(told).deepEquals([(ChatRefusal.goneKept, 'Nests')]);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    test('a chat deleted here needs no word', () async {
      await db.chatsDao.tombstoneWithOutbox('heron');

      await drainer.drain();

      check(await chat()).isNull();
      check(told).isEmpty();
    });
  });

  test('in the app the refusal is said', () {
    onFakeTime(() async {
      client.terminalWriteIds.add('heron');
      await change(folderId: const Value('marsh'));
      final said = <(ChatRefusal, String)>[];
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          hostChatChangeRefusedProvider.overrideWithValue(
            (refusal, title) => said.add((refusal, title)),
          ),
        ],
      );
      try {
        container.listen(syncEngineProvider, (_, _) {});
        await container.read(syncEngineProvider.notifier).drainNow();
        await Future<void>.delayed(const Duration(seconds: 5));

        check(said).deepEquals([(ChatRefusal.moved, 'About the heron')]);
        check((await chat())!.folderId).isNull();
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }
    });
  });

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
