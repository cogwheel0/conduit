import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

/// uuid4 format: version nibble must be 4, variant nibble 8/9/a/b.
final RegExp uuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

String paddedId(int i) => 'chat-${i.toString().padLeft(3, '0')}';

void main() {
  group('getChatList pagination', () {
    late FakeOpenWebUiServer server;

    setUp(() {
      server = FakeOpenWebUiServer();
      // 130 chats with strictly increasing updated_at so chat-130 is newest.
      for (var i = 1; i <= 130; i++) {
        server.seedChat(
          id: paddedId(i),
          blob: {'title': 'Chat $i'},
          createdAt: 1000 + i,
          updatedAt: 2000 + i,
        );
      }
    });

    test('returns all chats when page is null', () {
      check(server.getChatList()).length.equals(130);
    });

    test('pages are exactly 60 items', () {
      check(server.getChatList(page: 1)).length.equals(60);
      check(server.getChatList(page: 2)).length.equals(60);
      check(server.getChatList(page: 3)).length.equals(10);
      check(server.getChatList(page: 4)).isEmpty();
    });

    test('orders by updated_at descending across pages', () {
      final ids = [
        ...server.getChatList(page: 1),
        ...server.getChatList(page: 2),
        ...server.getChatList(page: 3),
      ].map((item) => item['id']).toList();

      final expected = [for (var i = 130; i >= 1; i--) paddedId(i)];
      check(ids).deepEquals(expected);
    });

    test('page 1 starts at the most recently updated chat', () {
      final first = server.getChatList(page: 1).first;
      check(first['id']).equals(paddedId(130));
      check(first['updated_at']).equals(2130);
    });

    test('page boundary is contiguous and non-overlapping', () {
      final page1 = server.getChatList(page: 1);
      final page2 = server.getChatList(page: 2);
      check(page1.last['id']).equals(paddedId(71));
      check(page2.first['id']).equals(paddedId(70));
    });
  });

  group('getChatList ordering tiebreak', () {
    test('equal updated_at falls back to id ascending', () {
      final server = FakeOpenWebUiServer();
      for (final id in ['bbb', 'aaa', 'ccc']) {
        server.seedChat(
          id: id,
          blob: {'title': id},
          createdAt: 1,
          updatedAt: 500,
        );
      }
      server.seedChat(
        id: 'zzz-newest',
        blob: {'title': 'newest'},
        createdAt: 1,
        updatedAt: 900,
      );

      final ids = server.getChatList().map((item) => item['id']).toList();
      check(ids).deepEquals(['zzz-newest', 'aaa', 'bbb', 'ccc']);
    });
  });

  group('getChatList filters', () {
    late FakeOpenWebUiServer server;

    setUp(() {
      server = FakeOpenWebUiServer();
      server.seedChat(
        id: 'plain',
        blob: {'title': 'plain'},
        createdAt: 1,
        updatedAt: 10,
      );
      server.seedChat(
        id: 'pinned',
        blob: {'title': 'pinned'},
        createdAt: 1,
        updatedAt: 20,
        pinned: true,
      );
      server.seedChat(
        id: 'foldered',
        blob: {'title': 'foldered'},
        createdAt: 1,
        updatedAt: 30,
        folderId: 'folder-1',
      );
      server.seedChat(
        id: 'archived',
        blob: {'title': 'archived'},
        createdAt: 1,
        updatedAt: 40,
        archived: true,
      );
    });

    List<Object?> ids({
      bool includePinned = false,
      bool includeFolders = false,
    }) => server
        .getChatList(
          includePinned: includePinned,
          includeFolders: includeFolders,
        )
        .map((item) => item['id'])
        .toList();

    test('excludes pinned, foldered, and archived by default', () {
      check(ids()).deepEquals(['plain']);
    });

    test('includePinned adds pinned chats', () {
      check(ids(includePinned: true)).deepEquals(['pinned', 'plain']);
    });

    test('includeFolders adds chats with a folder_id', () {
      check(ids(includeFolders: true)).deepEquals(['foldered', 'plain']);
    });

    test('archived chats are excluded even with both flags', () {
      check(ids(includePinned: true, includeFolders: true))
          .deepEquals(['foldered', 'pinned', 'plain']);
    });

    test('items have the ChatTitleIdResponse shape', () {
      final item = server.getChatList().single;
      check(
        item.keys.toSet(),
      ).deepEquals({'id', 'title', 'updated_at', 'created_at', 'last_read_at'});
      check(item['title']).equals('plain');
      check(item['created_at']).equals(1);
      check(item['updated_at']).equals(10);
    });
  });

  group('createChat', () {
    test('generates a uuid4 id on the server', () {
      final server = FakeOpenWebUiServer();
      final created = server.createChat({'title': 'Hello'});
      check(created['id']).isA<String>().matchesPattern(uuidV4);
    });

    test('generates unique ids across creations', () {
      final server = FakeOpenWebUiServer();
      final ids = <String>{
        for (var i = 0; i < 50; i++)
          server.createChat({'title': 'Chat $i'})['id'] as String,
      };
      check(ids).length.equals(50);
    });

    test('ignores a client-supplied id but stores the blob verbatim', () {
      final server = FakeOpenWebUiServer();
      final created = server.createChat({
        'id': 'client-chosen-id',
        'title': 'Hello',
      });
      check(created['id']).isA<String>().matchesPattern(uuidV4);
      check(created['id']).not((it) => it.equals('client-chosen-id'));
      // The id key inside the chat blob is untouched server-side.
      check(created['chat'])
          .isA<Map<String, dynamic>>()['id']
          .equals('client-chosen-id');
      check(server.getChatById('client-chosen-id')).isNull();
    });

    test('takes the title from the blob, defaulting to New Chat', () {
      final server = FakeOpenWebUiServer();
      check(server.createChat({'title': 'Custom'})['title']).equals('Custom');
      check(server.createChat(<String, dynamic>{})['title']).equals('New Chat');
    });

    test('stamps created_at and updated_at from the internal clock', () {
      final server = FakeOpenWebUiServer();
      server.tick(100);
      final created = server.createChat({'title': 'Hello'});
      check(created['created_at']).equals(100);
      check(created['updated_at']).equals(100);
    });

    test('uses an injected clock when provided', () {
      var now = 42;
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
      final created = server.createChat({'title': 'Hello'});
      check(created['created_at']).equals(42);

      now = 99;
      final updated = server.updateChat(created['id'] as String, {
        'history': <String, dynamic>{},
      });
      check(updated).isNotNull();
      check(updated!['updated_at']).equals(99);
    });

    test('returns a ChatResponse-shaped map', () {
      final server = FakeOpenWebUiServer();
      server.seedFolder('f1');
      final created = server.createChat({'title': 'Hello'}, folderId: 'f1');
      check(created.keys.toSet()).deepEquals({
        'id',
        'user_id',
        'title',
        'chat',
        'updated_at',
        'created_at',
        'share_id',
        'archived',
        'pinned',
        'meta',
        'folder_id',
        'tasks',
        'summary',
      });
      check(created['archived']).equals(false);
      check(created['pinned']).equals(false);
      check(created['folder_id']).equals('f1');
    });

    test('deep-copies the blob so later caller mutations are not visible', () {
      final server = FakeOpenWebUiServer();
      final blob = <String, dynamic>{
        'title': 'Hello',
        'history': <String, dynamic>{
          'messages': <String, dynamic>{},
          'currentId': null,
        },
      };
      final id = server.createChat(blob)['id'] as String;

      (blob['history'] as Map<String, dynamic>)['currentId'] = 'sneaky';
      final stored = server.getChatById(id)!['chat'] as Map<String, dynamic>;
      check((stored['history'] as Map<String, dynamic>)['currentId']).isNull();
    });
  });

  group('getChatById', () {
    test('returns null for a missing id', () {
      check(FakeOpenWebUiServer().getChatById('nope')).isNull();
    });

    test('returns the stored blob and envelope fields', () {
      final server = FakeOpenWebUiServer();
      server.seedChat(
        id: 'c1',
        blob: {
          'title': 'Seeded',
          'models': ['llama3'],
        },
        createdAt: 11,
        updatedAt: 22,
      );
      final chat = server.getChatById('c1')!;
      check(chat['id']).equals('c1');
      check(chat['title']).equals('Seeded');
      check(chat['created_at']).equals(11);
      check(chat['updated_at']).equals(22);
      check(chat['chat'])
          .isA<Map<String, dynamic>>()['models']
          .isA<List<Object?>>()
          .deepEquals(['llama3']);
    });

    test('returns a copy: mutating the result does not change the store', () {
      final server = FakeOpenWebUiServer();
      server.seedChat(
        id: 'c1',
        blob: {'title': 'Seeded'},
        createdAt: 1,
        updatedAt: 2,
      );
      final first = server.getChatById('c1')!;
      (first['chat'] as Map<String, dynamic>)['title'] = 'mutated';
      check(
        server.getChatById('c1')!['chat'] as Map<String, dynamic>,
      )['title'].equals('Seeded');
    });
  });

  group('updateChat', () {
    test('returns null for a missing id', () {
      check(FakeOpenWebUiServer().updateChat('nope', {'title': 'x'})).isNull();
    });

    test('restamps updated_at from the clock, keeping created_at', () {
      final server = FakeOpenWebUiServer();
      server.tick(10);
      final id = server.createChat({'title': 'Hello'})['id'] as String;
      server.tick(5);

      final updated = server.updateChat(id, {'history': <String, dynamic>{}})!;
      check(updated['created_at']).equals(10);
      check(updated['updated_at']).equals(15);
    });

    test('shallow-merges the incoming blob over the existing one '
        '(vendored route does {**existing, **incoming})', () {
      final server = FakeOpenWebUiServer();
      final id =
          server.createChat({
                'title': 'Hello',
                'models': ['llama3'],
                'params': {'temperature': 0.5},
              })['id']
              as String;

      final updated = server.updateChat(id, {
        'title': 'Renamed',
        'params': {'top_p': 0.9},
      })!;
      final blob = updated['chat'] as Map<String, dynamic>;
      // Untouched top-level keys survive.
      check(blob['models']).isA<List<Object?>>().deepEquals(['llama3']);
      // Provided top-level keys are replaced wholesale (not deep-merged).
      check(blob['params'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'top_p': 0.9});
      check(updated['title']).equals('Renamed');
    });

    test('re-derives title from the merged blob', () {
      final server = FakeOpenWebUiServer();
      // No title anywhere: stays New Chat.
      final id = server.createChat(<String, dynamic>{})['id'] as String;
      final updated = server.updateChat(id, {'models': <Object?>[]})!;
      check(updated['title']).equals('New Chat');

      // Existing title survives an update that omits it (merge keeps the key).
      final id2 = server.createChat({'title': 'Keep me'})['id'] as String;
      final updated2 = server.updateChat(id2, {'models': <Object?>[]})!;
      check(updated2['title']).equals('Keep me');
    });

    test('never rejects stale writes (no concurrency control)', () {
      var now = 100;
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
      final id = server.createChat({'title': 'v1'})['id'] as String;

      now = 200;
      check(server.updateChat(id, {'title': 'v2'})).isNotNull();

      // A write stamped from an earlier clock still wins unconditionally.
      now = 50;
      final stale = server.updateChat(id, {
        'title': 'v3-stale',
        'history': <String, dynamic>{},
      });
      check(stale).isNotNull();
      check(stale!['updated_at']).equals(50);
      check(server.getChatById(id)!['title']).equals('v3-stale');
    });

    Map<String, dynamic> answer(String content, {required bool done}) => {
      'id': 'a1',
      'parentId': null,
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': content,
      'done': done,
    };

    Map<String, dynamic> storedAnswer(FakeOpenWebUiServer server, String id) =>
        ((server.getChatById(id)!['chat'] as Map)['history']
                as Map)['messages']['a1']
            as Map<String, dynamic>;

    test('keeps the stored copy of an answer it holds as not done, or that '
        'the update sends as not done', () {
      final server = FakeOpenWebUiServer();
      final id =
          server.createChat({
                'history': {
                  'messages': {'a1': answer('', done: false)},
                  'currentId': 'a1',
                },
              })['id']
              as String;

      server.updateChat(id, {
        'history': {
          'messages': {'a1': answer('Gales veer', done: true)},
          'currentId': 'a1',
        },
      });
      check(storedAnswer(server, id))
        ..has((it) => it['content'], 'content').equals('')
        ..has((it) => it['done'], 'done').equals(false);

      server.saveFromTask(id, {
        'history': {
          'messages': {'a1': answer('Gales veer', done: true)},
          'currentId': 'a1',
        },
      });
      server.updateChat(id, {
        'history': {
          'messages': {'a1': answer('', done: false)},
          'currentId': 'a1',
        },
      });
      check(storedAnswer(server, id))
        ..has((it) => it['content'], 'content').equals('Gales veer')
        ..has((it) => it['done'], 'done').equals(true);
    });

    test('a chat\'s stop with no task finishes its unfinished answers with '
        'the text they hold, and one with a task running stops only the '
        'task', () {
      final server = FakeOpenWebUiServer();
      final id =
          server.createChat({
                'history': {
                  'messages': {'a1': answer('Gales', done: false)},
                  'currentId': 'a1',
                },
              })['id']
              as String;
      server.runTask(id, 'task-1');

      server.stopTasksByChat(id);
      check(server.getTaskIdsByChat(id)).isEmpty();
      check(storedAnswer(server, id))
          .has((it) => it['done'], 'done')
          .equals(false);

      server.stopTasksByChat(id);
      check(storedAnswer(server, id))
        ..has((it) => it['content'], 'content').equals('Gales')
        ..has((it) => it['done'], 'done').equals(true);
      check(server.chatStops).deepEquals([id, id]);
    });
  });

  // As `update_chat_by_id` and `get_chat_by_id` of Open WebUI 0.14.3 do.
  group('messages', () {
    late FakeOpenWebUiServer server;
    late String id;

    Map<String, dynamic> message(
      String id,
      String? parentId, {
      String role = 'user',
      Map<String, dynamic> also = const {},
    }) => {
      'id': id,
      'parentId': parentId,
      'childrenIds': <String>[],
      'role': role,
      'content': 'text of $id',
      'timestamp': 10,
      ...also,
    };

    Map<String, dynamic> history(
      List<Map<String, dynamic>> messages,
      String? currentId,
    ) => {
      'history': {
        'messages': {for (final m in messages) m['id'] as String: m},
        'currentId': currentId,
      },
    };

    Map<String, dynamic> chat() =>
        server.getChatById(id)!['chat'] as Map<String, dynamic>;
    Map<String, dynamic> stored() =>
        (chat()['history'] as Map)['messages'] as Map<String, dynamic>;
    String? end() => (chat()['history'] as Map)['currentId'] as String?;

    setUp(() {
      server = FakeOpenWebUiServer()..tick(10);
      id =
          server.createChat(
                history([
                  message('q1', null),
                  message(
                    'a1',
                    'q1',
                    role: 'assistant',
                    also: {'error': 'refused', 'note': 'own key'},
                  ),
                ], 'a1'),
              )['id']
              as String;
    });

    test('one an update leaves out stays, under its parent', () {
      final answer = server.updateChat(
        id,
        history([message('q1', null), message('a2', 'q1')], 'a2'),
      )!;
      check(stored().keys).unorderedEquals(['q1', 'a1', 'a2']);
      check((stored()['q1'] as Map)['childrenIds'] as List)
          .unorderedEquals(['a1', 'a2']);
      check(end()).equals('a2');
      // The answer to the update has it too.
      check((((answer['chat'] as Map)['history'] as Map)['messages'] as Map))
          .containsKey('a1');
    });

    test('an update that ends the chat above its last reply does not: the end '
        'moves below it', () {
      server.updateChat(id, history([message('q1', null)], 'q1'));
      check(end()).equals('a1');
    });

    test('a field of its own stays when an update leaves it out, another key '
        'goes', () {
      final answer = server.updateChat(
        id,
        history([
          message('q1', null),
          message('a1', 'q1', role: 'assistant', also: {'timestamp': 99}),
        ], 'a1'),
      )!;
      final a1 = stored()['a1'] as Map<String, dynamic>;
      check(a1)
        ..['error'].equals('refused')
        ..['timestamp'].equals(10)
        ..not((it) => it.containsKey('note'));
      // The answer to the update does not show it.
      check(
        (((answer['chat'] as Map)['history'] as Map)['messages'] as Map)['a1']
            as Map,
      ).not((it) => it.containsKey('error'));
    });

    test('one made in milliseconds keeps its place when an update leaves its '
        'time out', () {
      server.updateChat(
        id,
        history([
          message('q1', null),
          message(
            'a2',
            'q1',
            role: 'assistant',
            also: {'timestamp': 1798000000000},
          ),
        ], 'a2'),
      );
      check(stored()['a2'] as Map)['timestamp'].equals(1798000000000);

      server.updateChat(
        id,
        history([
          message('q1', null),
          {...message('a2', 'q1', role: 'assistant'), 'content': 'Two.'}
            ..remove('timestamp'),
        ], 'a2'),
      );
      check(stored()['a2'] as Map)
        ..['content'].equals('Two.')
        ..['timestamp'].equals(1798000000);
      check(stored().keys.last).equals('a2');
    });

    for (final before in [false, true]) {
      test('a blank author is the chat\'s owner, who can change the message, '
          '${before ? 'before' : 'since'} 0.13.5', () {
        server.messagesInChat = before;
        server.seedChat(
          id: 'blank',
          blob: history([
            message('q1', null, also: {'user_id': ''}),
          ], 'q1'),
          createdAt: 10,
          updatedAt: 10,
        );
        Map<String, dynamic> question() =>
            (((server.getChatById('blank')!['chat'] as Map)['history']
                        as Map)['messages']
                    as Map)['q1']
                as Map<String, dynamic>;
        check(question())['user_id'].equals(FakeOpenWebUiServer.userId);

        server.updateChat(
          'blank',
          history([
            {...message('q1', null), 'content': 'Any herons?'},
          ], 'q1'),
        );
        check(question())['content'].equals('Any herons?');
      });
    }

    // Before 0.13.5 the save asks for `user_id` alone; the rows since name
    // the author their message carried in `user` too.
    for (final before in [false, true]) {
      test('a message that names another author only in "user" '
          '${before ? 'can be changed before' : 'stays as it was since'} '
          '0.13.5', () {
        server.messagesInChat = before;
        server.seedChat(
          id: 'named',
          blob: history([
            message('q1', null, also: {
              'user': {'id': 'other'},
            }),
          ], 'q1'),
          createdAt: 10,
          updatedAt: 10,
        );
        server.updateChat(
          'named',
          history([
            {...message('q1', null), 'content': 'Any herons?'},
          ], 'q1'),
        );
        final messages =
            ((server.getChatById('named')!['chat'] as Map)['history']
                    as Map)['messages']
                as Map;
        check(messages['q1'] as Map)['content']
            .equals(before ? 'Any herons?' : 'text of q1');
      });
    }

    test('each names its author', () {
      check((stored()['a1'] as Map)['user_id'])
          .equals(FakeOpenWebUiServer.userId);
      check(((stored()['q1'] as Map)['user'] as Map)['id'])
          .equals(FakeOpenWebUiServer.userId);
      check(stored()['a1'] as Map).not((it) => it.containsKey('user'));
    });

    test('a change of other keys keeps updated_at', () {
      server.tick(5);
      check(server.updateChat(id, {'title': 'Herons'})!['updated_at'])
          .equals(10);
      check(server.updateChat(id, history([], 'a1'))!['updated_at']).equals(15);
    });

    test('a legacy list is read as a history, but before 0.13.5', () {
      final legacy = {
        'messages': [
          {'role': 'user', 'content': 'Any herons?'},
          {'id': 'a1', 'role': 'assistant', 'content': 'Two.'},
        ],
      };
      server.seedChat(id: 'list', blob: legacy, createdAt: 1, updatedAt: 1);
      final read = server.getChatById('list')!['chat'] as Map;
      check(read).not((it) => it.containsKey('messages'));
      final messages = (read['history'] as Map)['messages'] as Map;
      check(messages.keys).unorderedEquals(['0', 'a1']);
      check((messages['a1'] as Map)['parentId']).equals('0');
      check((read['history'] as Map)['currentId']).equals('a1');

      server
        ..messagesInChat = true
        ..seedChat(id: 'older', blob: legacy, createdAt: 1, updatedAt: 1);
      final older = server.getChatById('older')!['chat'] as Map;
      check(older).not((it) => it.containsKey('history'));
      check(older['messages'] as List).length.equals(2);

      // It says yes to a delete there, and deletes nothing.
      check(server.deleteChatMessage('older', 'a1')).isTrue();
      check((server.getChatById('older')!['chat'] as Map)['messages'] as List)
          .length
          .equals(2);
    });

    test('are kept by an update of a chat that holds them itself too', () {
      server.messagesInChat = true;
      final older =
          server.createChat(
                history([
                  message('q1', null),
                  message('a1', 'q1', role: 'assistant'),
                ], 'a1'),
              )['id']
              as String;
      server.updateChat(older, history([message('q1', null)], 'q1'));
      final read = server.getChatById(older)!['chat'] as Map;
      final kept = read['history'] as Map;
      check((kept['messages'] as Map).keys).unorderedEquals(['q1', 'a1']);
      check(kept['currentId']).equals('a1');
    });
  });

  group('folders', () {
    test('createChat throws a 404-equivalent for an unknown folder id', () {
      final server = FakeOpenWebUiServer();
      check(() => server.createChat({'title': 'x'}, folderId: 'missing'))
          .throws<FakeOpenWebUiHttpException>()
          .has((e) => e.statusCode, 'statusCode')
          .equals(404);
      check(
        because:
            'the vendored route rejects the chat before inserting it '
            '(routers/chats.py create_new_chat)',
        server.getChatList(includeFolders: true),
      ).isEmpty();
    });

    test('createChat accepts a folder registered via seedFolder', () {
      final server = FakeOpenWebUiServer();
      server.seedFolder('folder-1');
      final created = server.createChat({'title': 'x'}, folderId: 'folder-1');
      check(created['folder_id']).equals('folder-1');
    });

    test('createChat without a folder id needs no registered folders', () {
      final server = FakeOpenWebUiServer();
      check(server.createChat({'title': 'x'})['folder_id']).isNull();
    });

    test('seedChat registers its folder id as existing', () {
      final server = FakeOpenWebUiServer();
      server.seedChat(
        id: 'c1',
        blob: {'title': 'seeded'},
        createdAt: 1,
        updatedAt: 2,
        folderId: 'seeded-folder',
      );
      final created = server.createChat({
        'title': 'x',
      }, folderId: 'seeded-folder');
      check(created['folder_id']).equals('seeded-folder');
    });
  });

  group('deleteChat', () {
    test('removes an existing chat and returns true', () {
      final server = FakeOpenWebUiServer();
      final id = server.createChat({'title': 'Hello'})['id'] as String;

      check(server.deleteChat(id)).isTrue();
      check(server.getChatById(id)).isNull();
      check(server.getChatList()).isEmpty();
    });

    test('returns false for a missing id', () {
      check(FakeOpenWebUiServer().deleteChat('nope')).isFalse();
    });

    test('returns false when deleting twice', () {
      final server = FakeOpenWebUiServer();
      final id = server.createChat({'title': 'Hello'})['id'] as String;
      check(server.deleteChat(id)).isTrue();
      check(server.deleteChat(id)).isFalse();
    });
  });

  group('seedChat', () {
    test('uses explicit timestamps verbatim', () {
      final server = FakeOpenWebUiServer();
      server.tick(9999); // The clock must not influence seeded rows.
      server.seedChat(
        id: 'seeded',
        blob: {'title': 'Seeded'},
        createdAt: 123,
        updatedAt: 456,
      );
      final chat = server.getChatById('seeded')!;
      check(chat['created_at']).equals(123);
      check(chat['updated_at']).equals(456);
    });

    test('seeded timestamps drive list ordering', () {
      final server = FakeOpenWebUiServer();
      server.seedChat(
        id: 'old',
        blob: {'title': 'old'},
        createdAt: 1,
        updatedAt: 100,
      );
      server.seedChat(
        id: 'new',
        blob: {'title': 'new'},
        createdAt: 1,
        updatedAt: 200,
      );
      check(server.getChatList().map((item) => item['id']).toList())
          .deepEquals(['new', 'old']);
    });
  });
}
