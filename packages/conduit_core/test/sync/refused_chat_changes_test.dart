import 'dart:async';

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
  late IdRemapper remapper;
  late _Clock clock;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late PullSync pull;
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
    final locks = ConversationLocks();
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
          refused: RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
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

  Future<void> ask() => db.outboxDao.enqueue(
    kind: OutboxKind.requestCompletion,
    chatId: 'heron',
    payload: {'assistantMessageId': 'heron-a', 'model': 'm', 'toolIds': []},
  );
  Future<void> pulls() => pull.run().then((_) {});

  group('the server still shows the chat', () {
    setUp(() => client.terminalWriteIds.add('heron'));

    // The whole row: its models, settings and branch too.
    test('a refused change stays here as it is and is told once', () async {
      await change(title: const Value('Nests'));
      await db.chatsDao.patchChatParamsWithOutbox(
        'heron',
        set: const {'seed': 3},
        updatedAt: 2,
      );
      final before = await chat();

      await drainer.drain();
      for (var i = 0; i < 3; i++) {
        clock.now += 3600;
        await pulls();
        await drainer.drain();
      }

      check(await chat()).equals(before);
      check(told).deepEquals([(ChatRefusal.changed, 'Nests')]);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    test('the next change takes it along, before what waits behind '
        'it', () async {
      await change(title: const Value('Nests'));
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

    test('a deleted chat comes back with its messages, the unsent ones '
        'queued', () async {
      await writes('And in spring?');
      await db.chatsDao.tombstoneWithOutbox('heron');

      await drainer.drain();

      check((await chat())!.deleted).isFalse();
      check(await db.messagesDao.getForChat('heron')).length.equals(2);
      check(told.first).equals((ChatRefusal.deleted, 'About the heron'));
      client.terminalWriteIds.clear();
      await change(pinned: const Value(true));
      await drainer.drain();
      final sent = server.getChatById('heron')!['chat'] as Map;
      check(((sent['history'] as Map)['messages'] as Map).keys)
          .contains('heron-new');
    });

    test('a chat deleted while the server is asked stays deleted', () async {
      final asked = Completer<void>();
      client.chatFetchGate = asked.future;
      client.chatFetchStarts.clear();
      await change(title: const Value('Nests'));
      final drained = drainer.drain();
      while (client.chatFetchStarts.isEmpty) {
        await pumpEventQueue();
      }
      await db.chatsDao.tombstoneWithOutbox('heron');
      client.terminalWriteIds.clear();
      asked.complete();
      await drained;

      check(await chat()).isNull();
      check(server.getChatById('heron')).isNull();
      check(told).isEmpty();
    });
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

    test('a chat deleted here needs no word', () async {
      await db.chatsDao.tombstoneWithOutbox('heron');

      await drainer.drain();

      check(await chat()).isNull();
      check(told).isEmpty();
    });
  });

  test('in the app a refused move is said, and an open folder shows '
      'it', () {
    onFakeTime(() async {
      await change(folderId: const Value('drained'));
      final said = <(ChatRefusal, String)>[];
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          hostChatChangeRefusedProvider.overrideWithValue(
            (refusal, title) => said.add((refusal, title)),
          ),
        ],
      );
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
