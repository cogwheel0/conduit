import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_update_edits.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

const _chatId = 'srv-kiln';

/// A save after a change of the chat itself, such as its name, while the
/// server's messages have changed since this device read them.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;
  late List<Map<String, dynamic>> saves;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    saves = [];
    client = FakeSyncApiClient(server)
      ..onUpdateChat = (_, blob) => saves.add(blob);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
  });

  Map<String, dynamic> message(String id, String? parent, String content) => {
    'id': id,
    'parentId': parent,
    'childrenIds': <String>[],
    'role': id.startsWith('q') ? 'user' : 'assistant',
    'content': content,
    'timestamp': 100,
    if (!id.startsWith('q')) ...{'model': 'kettle-model', 'done': true},
  };

  Map<String, dynamic> history() =>
      (server.getChatById(_chatId)!['chat'] as Map)['history']
          as Map<String, dynamic>;

  Map<String, dynamic> stored() =>
      history()['messages'] as Map<String, dynamic>;

  String said(String id) => (stored()[id] as Map)['content'] as String;

  /// Stores the chat on the server as another device leaves it: [change] made
  /// to its history.
  void elsewhere(
    void Function(Map<String, dynamic> history, Map<String, dynamic> messages)
    change,
  ) {
    final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    final history = chat['history'] as Map<String, dynamic>;
    change(history, history['messages'] as Map<String, dynamic>);
    server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6500);
  }

  /// One question with two answers, the second shown, and a turn after it.
  setUp(() async {
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {
            'q1': {
              ...message('q1', null, 'Which glaze?'),
              'childrenIds': ['a1', 'b1'],
            },
            'a1': message('a1', 'q1', 'Celadon.'),
            'b1': message('b1', 'q1', 'Tenmoku.'),
          },
          'currentId': 'b1',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  });

  Future<void> rename() async {
    await db.chatsDao.updateEnvelopeWithOutbox(
      _chatId,
      title: const Value('Glazes'),
      enqueue: true,
    );
    await push.pushUpdateChat(_chatId);
    check(server.getChatById(_chatId)!['title']).equals('Glazes');
  }

  Map<dynamic, dynamic> named(int save) =>
      (saves[save]['history'] as Map)['messages'] as Map;

  Future<ChatRow> chat() async => (await db.chatsDao.getChat(_chatId))!;

  Future<String?> here(String id) async =>
      (await db.messagesDao.getMessage(_chatId, id))?.content;

  test(
    'leaves the server its newer text, which the next pull brings',
    () async {
      elsewhere((_, messages) => messages['a1']['content'] = 'Celadon, thin.');
      await rename();
      check(said('a1')).equals('Celadon, thin.');
      await pull.pullChat(_chatId);
      check(await here('a1')).equals('Celadon, thin.');
      check((await chat()).title).equals('Glazes');
    },
  );

  test('leaves the server what it has beside the text', () async {
    elsewhere((_, messages) => messages['a1']['annotation'] = {'rating': 1});
    await rename();
    check((stored()['a1'] as Map)['annotation']).isNotNull();
    await pull.pullChat(_chatId);
    check((await db.messagesDao.getMessage(_chatId, 'a1'))!.payload)
        .contains('annotation');
  });

  test('brings back no message deleted elsewhere, however often', () async {
    elsewhere((_, messages) {
      messages.remove('a1');
      messages['q1']['childrenIds'] = ['b1'];
    });
    await rename();
    await push.pushUpdateChat(_chatId);
    check(stored().keys).unorderedEquals(['q1', 'b1']);
    await pull.pullChat(_chatId);
    check(await here('a1')).isNull();
  });

  // As `machine_id` from Open WebUI 0.13.5 on, and as `terminal_id` on 0.13.4.
  for (final key in ['machine_id', 'terminal_id']) {
    test('leaves the terminal that the server keeps with the chat as `$key`, '
        'also one chosen elsewhere meanwhile', () async {
      Map<String, dynamic> there() =>
          server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      Future<Object?> noted() async =>
          assembleConversation(
            await chat(),
            await db.messagesDao.getForChat(_chatId),
          ).metadata[kChatMachineMetadataKey];

      var at = 6500;
      void choose(String? terminal) => server.seedChat(
        id: _chatId,
        blob: {...there(), key: terminal},
        createdAt: 100,
        updatedAt: at++,
      );

      check(await noted()).isNull();
      choose(null);
      await pull.pullChat(_chatId);
      check(await noted()).equals('');
      choose('quay');
      await pull.pullChat(_chatId);
      check(await noted()).equals('quay');

      choose('box');
      await rename();
      check(there()[key]).equals('box');
      await pull.pullChat(_chatId);
      check(await noted()).equals('box');
      await rename();
      check(there()[key]).equals('box');
      check(saves).every((save) => save.not((it) => it.containsKey(key)));
    });
  }

  test('leaves the branch another device chose', () async {
    elsewhere((history, _) => history['currentId'] = 'a1');
    await rename();
    check(history()['currentId']).equals('a1');
    await pull.pullChat(_chatId);
    check((await chat()).currentMessageId).equals('a1');
  });

  test('sends the branch chosen here', () async {
    await db.chatsDao.patchChatCurrentMessageWithOutbox(
      _chatId,
      'a1',
      updatedAt: 7000,
    );
    await rename();
    check(history()['currentId']).equals('a1');
    check(named(0)).isEmpty();
  });

  test('waits for no answer that is being written elsewhere', () async {
    elsewhere((_, messages) {
      messages['a1']
        ..['content'] = 'Cel'
        ..['done'] = false;
    });
    server.runTask(_chatId, 'task-1');
    await rename();
    check(said('a1')).equals('Cel');
  });

  // The browser saves a new file list without its messages, which does not date
  // the chat: no other device reads it again.
  for (final (name, change) in [
    ('a rename', rename),
    (
      'an edited answer',
      () async {
        await db.chatsDao.saveAnswerTextWithOutbox(
          _chatId,
          'a1',
          text: 'Celadon, thick.',
          updatedAt: 7000,
        );
        await push.pushUpdateChat(_chatId);
        check(said('a1')).equals('Celadon, thick.');
      },
    ),
    (
      'a change queued by an old version',
      () =>
          push.pushUpdateChat(_chatId, edits: ChatUpdateEdits.decode('{}')),
    ),
  ]) {
    test('$name leaves the server its files, computer and what this app does '
        'not know', () async {
      server.updateChat(_chatId, {
        'files': [
          {'id': 'f1', 'name': 'cones.pdf'},
        ],
        'machine_id': 'shed',
        'working_directory': '/kiln',
        'glaze_index': 1,
      });
      await pull.pullChat(_chatId);
      const newer = {
        'files': [
          {'id': 'f1', 'name': 'cones.pdf'},
          {'id': 'f2', 'name': 'ash.pdf'},
        ],
        'machine_id': 'studio',
        'working_directory': '/glazes',
        'glaze_index': 2,
      };
      server.updateChat(_chatId, newer);

      await change();

      final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      check({for (final key in newer.keys) key: chat[key]}).deepEquals(newer);
    });
  }

  test('is up to date when nothing changed elsewhere', () async {
    await rename();
    check(named(0)).isEmpty();
    check((await chat()).serverUpdatedAt).equals(7000);
    check((await chat()).dirty).isFalse();
  });

  for (final (name, prepare) in <(String, Future<void> Function())>[
    (
      'to a server that may drop what is left out',
      () async => client.keepsLeftOut = false,
    ),
  ]) {
    test('names every message $name', () async {
      await prepare();
      await rename();
      check(named(0).keys).unorderedEquals(['q1', 'a1', 'b1']);
    });
  }

  test('keeps the last edit when the save before it arrives late', () async {
    Future<void> edit(String text) => db.chatsDao.saveAnswerTextWithOutbox(
      _chatId,
      'a1',
      text: text,
      updatedAt: 7000,
    );
    // There and back once: from now on the message is the same each time.
    for (final text in ['Ash.', 'Celadon.']) {
      await edit(text);
      await push.pushUpdateChat(_chatId);
    }
    await pull.pullChat(_chatId);

    await edit('Ash.');
    late Map<String, dynamic> late;
    client.onUpdateChat = (_, blob) {
      late = blob;
      throw StateError('timed out');
    };
    await check(push.pushUpdateChat(_chatId)).throws<StateError>();
    client.onUpdateChat = null;
    await pull.pullChat(_chatId);
    await edit('Celadon.');
    server.updateChat(_chatId, late);

    await push.pushUpdateChat(_chatId);
    check(said('a1')).equals('Celadon.');
    await pull.pullChat(_chatId);
    check(await here('a1')).equals('Celadon.');
  });

  test('names none once edits made here are confirmed', () async {
    await db.chatsDao.saveAnswerTextWithOutbox(
      _chatId,
      'a1',
      text: 'Ash.',
      updatedAt: 7000,
    );
    await push.pushUpdateChat(_chatId);
    await rename();
    check(named(1)).isEmpty();
  });

  test('still names none after one that failed', () async {
    client.failWriteIds.add(_chatId);
    await check(rename()).throws<StateError>();
    client.failWriteIds.clear();
    await rename();
    check(named(1)).isEmpty();
  });

  test('sends the messages again to a server that has none of them', () async {
    client.onUpdateChat = (_, blob) {
      saves.add(blob);
      // An older version again: it keeps nothing a save leaves out.
      if (saves.length > 1) return;
      client.keepsLeftOut = false;
      elsewhere((_, messages) => messages.clear());
    };
    await rename();
    check(saves).length.equals(2);
    check(stored().keys).unorderedEquals(['q1', 'a1', 'b1']);
    check(history()['currentId']).equals('b1');
  });
}
