import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Its version cannot be read again.
  bool versionFails = false;

  /// A save lands, and nothing is heard of it.
  bool losesAnswers = false;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    final answer = await super.updateChat(id, fullBlob);
    return losesAnswers ? throw StateError('no answer') : answer;
  }

  @override
  Future<bool> keepsAnswersLeftOut({bool again = false}) async =>
      again && versionFails
      ? throw StateError('no version')
      : super.keepsAnswersLeftOut(again: again);
}

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

const _chatId = 'srv-kiln';

typedef _Messages = Map<String, dynamic>;

/// A save after a change of a message, while the server's other messages have
/// changed since this device read them.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;
  late List<Map<String, dynamic>> saves;

  Map<String, dynamic> message(String id, String? parent, String content) => {
    'id': id,
    'parentId': parent,
    'childrenIds': <String>[],
    'role': id.startsWith('q') ? 'user' : 'assistant',
    'content': content,
    'timestamp': 100 + ['q1', 'a1', 'b1', 'q2', 'a2'].indexOf(id),
    if (!id.startsWith('q')) ...{'model': 'kettle-model', 'done': true},
  };

  /// A question with two answers, and a turn after the second.
  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    saves = [];
    client = _Client(server)..onUpdateChat = (_, blob) => saves.add(blob);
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
            'b1': {
              ...message('b1', 'q1', 'Tenmoku.'),
              'childrenIds': ['q2'],
            },
            'q2': {
              ...message('q2', 'b1', 'How hot?'),
              'childrenIds': ['a2'],
            },
            'a2': message('a2', 'q2', 'Cone ten.'),
          },
          'currentId': 'a2',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  });

  Map<String, dynamic> history() =>
      (server.getChatById(_chatId)!['chat'] as Map)['history']
          as Map<String, dynamic>;

  _Messages stored() => history()['messages'] as _Messages;

  String? said(String id) => (stored()[id] as Map?)?['content'] as String?;

  String? under(String id) => (stored()[id] as Map?)?['parentId'] as String?;

  Future<String?> here(String id) async =>
      (await db.messagesDao.getMessage(_chatId, id))?.content;

  /// Stores the chat on the server as another device leaves it.
  void elsewhere(void Function(Map<String, dynamic> history, _Messages) change) {
    final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    final history = chat['history'] as Map<String, dynamic>;
    change(history, history['messages'] as _Messages);
    server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6500);
  }

  Future<void> edit(String id, String text) =>
      db.chatsDao.saveAnswerTextWithOutbox(
        _chatId,
        id,
        text: text,
        updatedAt: 7000,
      );

  Future<void> rename() => db.chatsDao.updateEnvelopeWithOutbox(
    _chatId,
    title: const Value('Glazes'),
    enqueue: true,
  );

  /// A question under [parent] and its answer, sent here.
  Future<void> ask(String parent) => db.chatsDao.appendMessagesWithUpdateOp(
    chatId: _chatId,
    messages: [
      for (final json in [
        message('q3', parent, 'And the clay?'),
        message('a3', 'q3', 'Stoneware.'),
      ])
        MessageRowData(
          id: json['id'] as String,
          chatId: _chatId,
          parentId: json['parentId'] as String?,
          role: json['role'] as String,
          content: json['content'] as String,
          createdAt: 7000,
          orderIndex: 0,
          payload: json,
        ),
    ],
    currentMessageId: 'a3',
    updatedAt: 7000,
    enqueueCompletion: false,
  );

  Set<Object?> named(int save) =>
      ((saves[save]['history'] as Map)['messages'] as Map).keys.toSet();

  Future<void> both(Map<String, String?> says) async {
    await pull.pullChat(_chatId);
    for (final MapEntry(key: id, value: text) in says.entries) {
      check(said(id)).equals(text);
      check(await here(id)).equals(text);
    }
  }

  for (final (what, change, names) in [
    ('an edit', () => edit('b1', 'Ash.'), {'b1'}),
    ('a new turn', () => ask('a2'), {'q3', 'a3'}),
    (
      'an answer saved as a copy',
      () => db.chatsDao.insertAnswerCopyWithOutbox(
        _chatId,
        'b1',
        copyId: 'c1',
        text: 'Ash.',
        updatedAt: 7000,
      ),
      {'c1'},
    ),
    ('a rename with an edit', () async {
      await edit('b1', 'Ash.');
      await rename();
    }, {'b1'}),
  ]) {
    test('$what names what it changed, and what changed elsewhere '
        'stays', () async {
      elsewhere((_, messages) {
        messages['a1']['content'] = 'Celadon, thin.';
        messages['q1']['content'] = 'Which glaze, then?';
      });
      await change();
      await push.pushUpdateChat(_chatId);
      check(named(0)).unorderedEquals(names);
      check(saves).length.equals(1);
      await both({'a1': 'Celadon, thin.', 'q1': 'Which glaze, then?'});
      if (names.contains('b1')) await both({'b1': 'Ash.'});
      if (names.contains('q3')) await both({'q3': 'And the clay?'});
    });
  }

  test('a second save before a pull overwrites nothing either', () async {
    elsewhere((_, messages) => messages['a1']['content'] = 'Celadon, thin.');
    for (final text in ['Ash.', 'Ash, thick.']) {
      await edit('b1', text);
      await push.pushUpdateChat(_chatId);
    }
    check(saves).length.equals(2);
    await both({'a1': 'Celadon, thin.', 'b1': 'Ash, thick.'});
  });

  test('a change no write marked goes, while the server has the copy it was '
      'made from', () async {
    Future<void> unmarked(String id) => db.customStatement(
      "UPDATE messages SET payload = replace(payload, '.', '!') "
      "WHERE id = '$id'",
    );
    elsewhere((_, messages) => messages['a1']['content'] = 'Celadon, thin.');
    await unmarked('a1');
    await unmarked('a2');
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    check(named(1)).unorderedEquals(['a2']);
    await both({'a1': 'Celadon, thin.', 'a2': 'Cone ten!', 'b1': 'Ash.'});
  });

  Future<void> merge(String id, [String text = 'Both']) =>
      db.chatsDao.patchMessageMergedWithOutbox(
        _chatId,
        id,
        merged: {'content': text, 'status': true},
        updatedAt: 7000,
      );
  Future<void> call(String id) => db.chatsDao.patchMessageVoice(
    _chatId,
    id,
    voice: {'duration': 4},
    updatedAt: 7000,
    enqueueUpdate: true,
  );
  Map<String, dynamic> sent(int save, String id) =>
      ((saves[save]['history'] as Map)['messages'] as Map)[id]
          as Map<String, dynamic>;
  Object? mergedThere(String id) =>
      (stored()[id]['merged'] as Map?)?['content'];

  group('a change beside the text', () {
    void changeThere() =>
        elsewhere((_, messages) => messages['a2']['content'] = 'Cone nine.');

    for (final (what, change, field) in [
      ('merged answers', () => merge('a2'), 'merged'),
      ('the record of a call', () => call('a2'), 'meta'),
    ]) {
      test('$what: the text changed elsewhere stays, however often it is '
          'saved', () async {
        changeThere();
        for (var n = 0; n < 2; n++) {
          await change();
          await push.pushUpdateChat(_chatId);
        }
        for (final save in [0, 1]) {
          check(sent(save, 'a2').keys)
            ..not((it) => it.contains('content'))
            ..contains(field)
            ..contains('parentId');
        }
        check(saves).length.equals(2);
        await both({'a2': 'Cone nine.'});
        check(stored()['a2'][field]).isNotNull();
      });
    }

    test('goes with the text once that changed here too', () async {
      for (final (id, first, then) in [
        ('a1', () => edit('a1', 'Here.'), () => merge('a1')),
        ('a2', () => edit('a2', 'Here.'), () => call('a2')),
        ('b1', () => merge('b1'), () => edit('b1', 'Here.')),
      ]) {
        elsewhere((_, messages) => messages[id]['content'] = 'There.');
        await first();
        await then();
      }
      await push.pushUpdateChat(_chatId);
      await both({'a1': 'Here.', 'a2': 'Here.', 'b1': 'Here.'});
      check(mergedThere('a1')).equals('Both');
      check(stored()['a2']['meta']).isNotNull();
      check(mergedThere('b1')).equals('Both');
    });

    test('goes with a text that may never have arrived', () async {
      await edit('a2', 'Here.');
      client.losesAnswers = true;
      await check(push.pushUpdateChat(_chatId)).throws<Object>();
      client.losesAnswers = false;
      await call('a2');
      await push.pushUpdateChat(_chatId);
      await both({'a2': 'Here.'});
    });

    test('goes with the text of a message the server never had', () async {
      await ask('a2');
      await merge('a3');
      await push.pushUpdateChat(_chatId);
      check(sent(0, 'a3')['content']).equals('Stoneware.');
      await both({'a3': 'Stoneware.'});
      check(mergedThere('a3')).equals('Both');
    });

    test(
      'goes with the text where nothing is known of the server\'s',
      () async {
        await db.customStatement('UPDATE messages SET server_print = NULL');
        await merge('a2');
        await push.pushUpdateChat(_chatId);
        check(sent(0, 'a2')['content']).equals('Cone ten.');
        // As an earlier version of the app noted it: without its text.
        await pull.pullChat(_chatId);
        await db.customStatement(
          "UPDATE messages SET server_print = substr(server_print, 1, "
          "instr(server_print || char(10), char(10)) - 1)",
        );
        await merge('a2', 'Again');
        await push.pushUpdateChat(_chatId);
        check(sent(1, 'a2')['content']).equals('Cone ten.');
      },
    );

    test('brings the text of one deleted elsewhere again', () async {
      elsewhere((history, messages) {
        messages.remove('a2');
        history['currentId'] = 'q2';
      });
      await merge('a2');
      await push.pushUpdateChat(_chatId);
      check(sent(0, 'a2').keys).not((it) => it.contains('content'));
      check(sent(1, 'a2')['content']).equals('Cone ten.');
      check(said('a2')).equals('Cone ten.');
      check(under('a2')).equals('q2');
      await both({'a2': 'Cone ten.'});
      check(mergedThere('a2')).equals('Both');
    });

    test(
      'still leaves the text to the server after a save that failed',
      () async {
        changeThere();
        await merge('a2');
        client.losesAnswers = true;
        await check(push.pushUpdateChat(_chatId)).throws<Object>();
        client.losesAnswers = false;
        await push.pushUpdateChat(_chatId);
        await both({'a2': 'Cone nine.'});
        check(mergedThere('a2')).equals('Both');
      },
    );

    test('goes with a text changed back here while a save of another may still '
        'arrive', () async {
      late Map<String, dynamic> late;
      await edit('a2', 'Cone six.');
      client.onUpdateChat = (_, blob) {
        late = blob;
        throw StateError('timed out');
      };
      await check(push.pushUpdateChat(_chatId)).throws<StateError>();
      client.onUpdateChat = null;
      await pull.pullChat(_chatId);
      await edit('a2', 'Cone ten.');
      await merge('a2');
      server.updateChat(_chatId, late);
      await push.pushUpdateChat(_chatId);
      await both({'a2': 'Cone ten.'});
    });

    test(
      'leaves the text to the server also after a pull before the save',
      () async {
        await merge('a2');
        elsewhere(
          (_, messages) => messages['a1']['content'] = 'Celadon, thin.',
        );
        await pull.pullChat(_chatId);
        changeThere();
        await push.pushUpdateChat(_chatId);
        await both({'a1': 'Celadon, thin.', 'a2': 'Cone nine.'});
        check(mergedThere('a2')).equals('Both');
      },
    );

    test('leaves the chat to be read again, also when the save named every '
        'message', () async {
      changeThere();
      await db.customStatement('UPDATE messages SET dirty = 1');
      await merge('a2');
      await push.pushUpdateChat(_chatId);
      final date = (await db.chatsDao.getChat(_chatId))!.serverUpdatedAt!;
      check(date)
          .isLessThan(server.getChatById(_chatId)!['updated_at'] as int);
    });

    // The app's own order: what changed elsewhere arrives before the save goes.
    for (final (what, change, field) in [
      ('merged answers', () => merge('a2'), 'merged'),
      ('the record of a call', () => call('a2'), 'meta'),
    ]) {
      test('$what waiting for a save: a pull brings the text changed elsewhere '
          'first, and it stays', () async {
        await change();
        changeThere();
        await pull.pullChat(_chatId);
        check(await here('a2')).equals('Cone nine.');
        await push.pushUpdateChat(_chatId);
        check(sent(0, 'a2').keys)
          ..not((it) => it.contains('content'))
          ..contains(field);
        await both({'a2': 'Cone nine.'});
        check(stored()['a2'][field]).isNotNull();
      });
    }

    test('a pull leaves a text changed here, and takes no empty one', () async {
      await edit('b1', 'Here.');
      await merge('a2');
      elsewhere((_, messages) {
        messages['b1']['content'] = 'There.';
        messages['a2']['content'] = '';
      });
      await pull.pullChat(_chatId);
      check(await here('b1')).equals('Here.');
      check(await here('a2')).equals('Cone ten.');
      await push.pushUpdateChat(_chatId);
      await both({'b1': 'Here.', 'a2': 'Cone ten.'});
    });

    test('is repaired after all where the chat could not be read: deleted '
        'elsewhere, its text comes back on both sides', () async {
      elsewhere((history, messages) {
        messages.remove('a2');
        history['currentId'] = 'q2';
      });
      await edit('b1', 'Ash.');
      await rename();
      await merge('a2');
      await db.customStatement('UPDATE chats SET last_read_at = 6600');
      client.failChatIds.add(_chatId);
      await push.pushUpdateChat(_chatId);
      client.failChatIds.clear();
      check(said('a2')).equals('');
      // What the server has of it nobody has seen.
      final chat = (await db.chatsDao.getChat(_chatId))!;
      check(chat.lastReadAt).equals(6600);
      check(chat.dirty).isTrue();
      // As the outbox leaves it: that save is done.
      await db.customStatement('DELETE FROM outbox_ops');
      elsewhere((_, messages) => messages['b1']['content'] = 'Ash, thick.');
      await pull.pullChat(_chatId);
      check(await db.outboxDao.hasUnconfirmedUpdate(_chatId)).isTrue();
      check(await here('a2')).equals('Cone ten.');
      await push.pushUpdateChat(_chatId);
      check(named(1)).deepEquals({'a2'});
      check(saves[1]).not((it) => it.containsKey('title'));
      await both({'a2': 'Cone ten.', 'b1': 'Ash, thick.'});
      check(mergedThere('a2')).equals('Both');
    });

    test('counts as saved where the chat can not be read afterwards', () async {
      changeThere();
      await edit('b1', 'Ash.');
      await merge('a2');
      client.failChatIds.add(_chatId);
      await push.pushUpdateChat(_chatId);
      client.failChatIds.clear();
      elsewhere((_, messages) => messages['b1']['content'] = 'Ash, thick.');
      // Whatever is still to go takes nothing of that.
      await rename();
      await merge('a2', 'Again');
      await push.pushUpdateChat(_chatId);
      check(named(1)).deepEquals({'a2'});
      await both({'b1': 'Ash, thick.', 'a2': 'Cone nine.'});
      check(mergedThere('a2')).equals('Again');
    });

    test('goes with the text to a server that would lose it', () async {
      client.mergesFields = false;
      await merge('a2');
      await push.pushUpdateChat(_chatId);
      check(sent(0, 'a2')['content']).equals('Cone ten.');
      // Nor when it can't be asked which it is.
      client
        ..mergesFields = true
        ..versionFails = true;
      await merge('a2', 'Again');
      await push.pushUpdateChat(_chatId);
      check(sent(1, 'a2')['content']).equals('Cone ten.');
    });
  });

  test('an edit leaves the branch another device chose', () async {
    elsewhere((history, _) => history['currentId'] = 'a1');
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    check(history()['currentId']).equals('a1');
  });

  test('a new turn is shown last', () async {
    await ask('a2');
    await push.pushUpdateChat(_chatId);
    check(history()['currentId']).equals('a3');
  });

  test('the text changed here wins over one changed elsewhere', () async {
    elsewhere((_, messages) => messages['b1']['content'] = 'Shino.');
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    await both({'b1': 'Ash.'});
  });

  test('a message under one deleted elsewhere hangs on the nearest still '
      'there, and brings nothing back', () async {
    elsewhere((history, messages) {
      messages
        ..remove('q2')
        ..remove('a2');
      messages['b1']['childrenIds'] = <String>[];
      history['currentId'] = 'b1';
    });
    await ask('a2');
    await push.pushUpdateChat(_chatId);
    check(stored().keys).unorderedEquals(['q1', 'a1', 'b1', 'q3', 'a3']);
    check((under('q3'), under('a3'))).equals(('b1', 'q3'));
    check(history()['currentId']).equals('a3');
    await both({'q2': null, 'a2': null, 'q3': 'And the clay?'});
    check((await db.messagesDao.getMessage(_chatId, 'q3'))!.parentId)
        .equals('b1');
  });

  test('a message never known to be there follows, unmarked', () async {
    await ask('a2');
    await (db.update(db.messages)..where((t) => t.id.equals('q3'))).write(
      const MessagesCompanion(dirty: Value(false)),
    );
    await push.pushUpdateChat(_chatId);
    check(named(0)).unorderedEquals(['a3']);
    check(under('a3')).equals('q3');
    await both({'q3': 'And the clay?', 'a3': 'Stoneware.'});
  });

  test('a chat emptied elsewhere stays so', () async {
    void emptied() => elsewhere((history, messages) {
      messages.clear();
      history['currentId'] = null;
    });
    emptied();
    await rename();
    // Whether the server drops what it isn't sent can't be told: neither can
    // whether these were deleted.
    client.versionFails = true;
    await check(push.pushUpdateChat(_chatId)).throws<StateError>();
    check(stored()).isEmpty();
    client.versionFails = false;
    await push.pushUpdateChat(_chatId);
    check(stored()).isEmpty();
    check(server.getChatById(_chatId)!['title']).equals('Glazes');

    await ask('a2');
    await push.pushUpdateChat(_chatId);
    check(stored().keys).unorderedEquals(['q3', 'a3']);
    check(under('q3')).isNull();
    await both({'q1': null, 'a2': null, 'q3': 'And the clay?'});
  });

  test(
    'an unmarked change of a message saved here goes before any pull',
    () async {
      await ask('a2');
      await push.pushUpdateChat(_chatId);
      // The server notes who sent it.
      check((stored()['a3'] as Map)['user_id']).isNotNull();
      await db.customStatement(
        "UPDATE messages SET payload = replace(payload, '.', '!') "
        "WHERE id = 'a3'",
      );
      await edit('b1', 'Ash.');
      await push.pushUpdateChat(_chatId);
      await both({'a3': 'Stoneware!', 'b1': 'Ash.'});
    },
  );

  test('one deleted elsewhere stays so after a save that failed', () async {
    elsewhere((_, messages) {
      messages.remove('a1');
      messages['q1']['childrenIds'] = ['b1'];
    });
    await edit('b1', 'Ash.');
    client.failWriteIds.add(_chatId);
    await check(push.pushUpdateChat(_chatId)).throws<StateError>();
    client.failWriteIds.clear();
    await push.pushUpdateChat(_chatId);
    await both({'a1': null, 'b1': 'Ash.'});
  });

  test('a text changed in the second it was read is not put back', () async {
    final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    ((chat['history'] as Map)['messages'] as Map)['a1']['content'] = 'Newer.';
    server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6000);
    await pull.mergeChatResponseForAdapter((await client.getChatRaw(_chatId))!);
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    await both({'a1': 'Newer.', 'b1': 'Ash.'});
  });

  test('a question answered again is saved under what it follows, also where '
      'the whole chat goes', () async {
    client.keepsLeftOut = false;
    MessageRowData row(String id, String? parent) {
      final json = message(id, parent, 'Shino.');
      return MessageRowData(
        id: id,
        chatId: _chatId,
        parentId: parent,
        role: json['role'] as String,
        content: json['content'] as String,
        createdAt: 7000,
        orderIndex: 0,
        payload: json,
      );
    }

    await db.messagesDao.upsertLocalEchoTurn(
      chatId: _chatId,
      user: row('q2', 'b1'),
      assistant: row('c2', 'q2'),
    );
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    check(named(0)).contains('q2');
    check(under('q2')).equals('b1');
  });

  test('a server that may drop what is left out gets everything', () async {
    client.keepsLeftOut = false;
    await edit('b1', 'Ash.');
    await push.pushUpdateChat(_chatId);
    check(named(0)).unorderedEquals(['q1', 'a1', 'b1', 'q2', 'a2']);
  });
}
