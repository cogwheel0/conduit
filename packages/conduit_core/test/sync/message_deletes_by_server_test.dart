import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

/// One chat on an Open WebUI server, over HTTP.
abstract class _Server implements HttpClientAdapter {
  _Server(this.version);

  /// What it says of itself; null for one that says nothing.
  final String? version;

  _Json get chat;
  void save(_Json sent);

  /// Whether there is a route that deletes one message.
  bool delete(String id);

  /// Every save of the chat, as it was sent.
  final saves = <_Json>[];

  /// Runs ahead of the first delete of a message.
  void Function()? beforeDelete;

  /// Runs once the first delete of a message is done.
  void Function()? afterDelete;

  /// Whether the chat can't be read any more once it was saved.
  bool readFails = false;

  /// Runs whenever it is asked for its version.
  void Function()? asked;

  /// The messages it was asked to delete, in order.
  final deletes = <String>[];

  /// How many deletes of a message it takes before it fails.
  int? failsAfter;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    var status = 200;
    Object? body;
    switch ((options.method, options.path.split('/'))) {
      case (_, ['', 'api', 'config']):
        asked?.call();
        body = {'version': ?version};
      case ('GET', [..., 'chats', _]) when readFails && saves.isNotEmpty:
        status = 500;
      case ('GET', [..., 'chats', _]):
        body = {'id': 'chat', 'user_id': 'heron', 'chat': chat};
      case ('POST', [..., 'chats', _]):
        final sent = _copy((options.data as Map)['chat'] as Map);
        saves.add(sent);
        save(_copy(sent));
        body = {'id': 'chat', 'user_id': 'heron', 'chat': chat};
      case ('DELETE', [..., 'messages', final id]):
        deletes.add(id);
        beforeDelete?.call();
        beforeDelete = null;
        if (failsAfter case final left?) {
          failsAfter = left - 1;
          if (left <= 0) {
            status = 500;
            break;
          }
        }
        if (!delete(id)) {
          status = 405;
          body = {'detail': 'Method Not Allowed'};
        }
        afterDelete?.call();
        afterDelete = null;
      default:
        throw StateError('${options.method} ${options.path}');
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

_Json _copy(Map<dynamic, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as _Json;

/// Before Open WebUI 0.10.0: what is sent of a chat takes the place of what was
/// there, its history as one (`update_chat_by_id` in routers/chats.py, v0.9.6),
/// and no message can be deleted by itself.
class _Replaces extends _Server {
  _Replaces(super.version, this.chat);

  @override
  _Json chat;

  @override
  void save(_Json sent) => chat = {...chat, ...sent};

  @override
  bool delete(String id) => false;
}

/// From 0.10.0 on: messages are merged and their lists of replies made from
/// their parents. To 0.13.4 a message goes as it is sent, then field by field.
class _Merges extends _Server {
  _Merges(super.version, _Json chat, {required bool messagesInChat})
    : _server = FakeOpenWebUiServer(nowEpochSeconds: () => 1900000000)
        ..messagesInChat = messagesInChat {
    _id = _server.createChat(chat)['id'] as String;
  }

  final FakeOpenWebUiServer _server;
  late final String _id;

  @override
  _Json get chat => _copy(_server.getChatById(_id)!['chat'] as Map);

  @override
  void save(_Json sent) => _server.updateChat(_id, sent);

  @override
  bool delete(String id) => _server.deleteChatMessage(_id, id);
}

/// A chat of messages given as `id: parent`, open at [end]. `u` begins a
/// question's id, `t` a tool row's.
_Json _chat(Map<String, String?> parents, String end) => {
  'title': 'Harbour birds',
  'params': {'temperature': 0.2},
  'history': {
    'currentId': end,
    'messages': {
      for (final MapEntry(key: id, value: parent) in parents.entries)
        id: {
          'id': id,
          'role': switch (id[0]) {
            'u' => 'user',
            't' => 'tool',
            _ => 'assistant',
          },
          'content': 'Words of $id',
          'parentId': parent,
          'childrenIds': [
            for (final other in parents.entries)
              if (other.value == id) other.key,
          ],
          'timestamp': 1800000000,
          'annotation': {'rating': 1},
          if (id[0] == 'a') 'done': true,
        },
    },
  },
};

class _Shown extends ChatMessagesNotifier {
  _Shown(this.messages);

  final List<ChatMessage> messages;

  @override
  List<ChatMessage> build() => messages;

  @override
  void setMessages(List<ChatMessage> messages) => state = messages;
}

class _Open extends ActiveConversationNotifier {
  _Open(this.conversation);

  final Conversation conversation;

  @override
  Conversation? build() => conversation;
}

/// Deleting an answer takes nothing else along on any server Conduit talks to,
/// and leaves one whole tree there.
void main() {
  final servers = <String, _Server Function(_Json chat)>{
    'merges fields (0.14.3)': (chat) =>
        _Merges('0.14.3', chat, messagesInChat: false),
    'keeps what is left out (0.12.3)': (chat) =>
        _Merges('0.12.3', chat, messagesInChat: true),
    'merges messages (0.11.4)': (chat) =>
        _Merges('0.11.4', chat, messagesInChat: true),
    'replaces the history (0.9.6)': (chat) => _Replaces('0.9.6', chat),
    'replaces it and does not say its version': (chat) => _Replaces(null, chat),
  };

  ApiService apiOf(_Server server) {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://heron.example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'synthetic-token',
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    return api;
  }

  Future<void> delete(_Server server, List<String> ids) => ApiSyncApiClient(
    apiOf(server),
    ownsDatabase: (_) => true,
  ).deleteChatMessages('chat', ids);

  Map<String, _Json> messagesOf(_Server server) => {
    for (final MapEntry(:key, :value)
        in ((server.chat['history'] as Map)['messages'] as Map).entries)
      '$key': _copy(value as Map),
  };

  for (final MapEntry(key: kind, value: serverOf) in servers.entries) {
    for (final (what, parents, end, ids, left) in [
      (
        'an answer in the middle',
        {'u1': null, 'a1': 'u1', 'u2': 'a1', 'a2': 'u2'},
        'a2',
        ['a1'],
        {'u1': null, 'u2': 'u1', 'a2': 'u2'},
      ),
      (
        'the one of two answers that the next question follows',
        {'u1': null, 'a1': 'u1', 'b1': 'u1', 'u2': 'a1', 'a2': 'u2'},
        'a2',
        ['a1'],
        {'u1': null, 'b1': 'u1', 'u2': 'u1', 'a2': 'u2'},
      ),
      (
        'an answer before two versions of the next question',
        {
          'u1': null,
          'a1': 'u1',
          'u2': 'a1',
          'a2': 'u2',
          'u3': 'a1',
          'a3': 'u3',
        },
        'a3',
        ['a1'],
        {'u1': null, 'u2': 'u1', 'a2': 'u2', 'u3': 'u1', 'a3': 'u3'},
      ),
      (
        'an answer with tool rows',
        {
          'u1': null,
          'a1': 'u1',
          't1': 'a1',
          't2': 't1',
          'u2': 't2',
          'a2': 'u2',
        },
        'a2',
        ['a1'],
        {'u1': null, 'u2': 'u1', 'a2': 'u2'},
      ),
      (
        'two answers at once',
        {
          'u1': null,
          'a1': 'u1',
          'u2': 'a1',
          'a2': 'u2',
          'u3': 'a2',
          'a3': 'u3',
        },
        'a3',
        ['a1', 'a2'],
        {'u1': null, 'u2': 'u1', 'u3': 'u2', 'a3': 'u3'},
      ),
    ]) {
      test('a server that $kind: $what', () async {
        final server = serverOf(_chat(parents, end));
        final before = messagesOf(server);
        await delete(server, ids);

        final after = messagesOf(server);
        check({
          for (final MapEntry(:key, :value) in after.entries)
            key: value['parentId'],
        }).deepEquals(left);
        for (final MapEntry(key: id, value: message) in after.entries) {
          check(because: id, message['childrenIds'] as List).unorderedEquals([
            for (final other in left.entries)
              if (other.value == id) other.key,
          ]);
          for (final field in ['content', 'annotation', 'timestamp']) {
            check(
              because: '$id, $field',
              jsonEncode(message[field]),
            ).equals(jsonEncode(before[id]![field]));
          }
        }
        check((server.chat['history'] as Map)['currentId']).equals(end);
        check(server.chat['title']).equals('Harbour birds');
        check(server.chat['params'])
            .isA<Map>()
            .deepEquals({'temperature': 0.2});
      });
    }
  }

  test('before 0.10.0 the chat is written once, as it is by then', () async {
    final server = _Replaces(
      '0.9.6',
      _chat({'u1': null, 'a1': 'u1', 'u2': 'a1', 'a2': 'u2'}, 'a2'),
    );
    // Another device's question, after the chat was read for the first time.
    server.beforeDelete = () => server.chat = _chat({
      'u1': null,
      'a1': 'u1',
      'u2': 'a1',
      'a2': 'u2',
      'u3': 'a2',
    }, 'u3');
    await delete(server, ['a1']);
    check(server.saves).length.equals(1);
    check(messagesOf(server).keys).unorderedEquals(['u1', 'u2', 'a2', 'u3']);
  });

  test(
    'a server that says nothing keeps its open branch as a reply moves',
    () async {
      final server = _Replaces(
        null,
        _chat({'u1': null, 'a1': 'u1', 'u2': 'a1', 'a2': 'u2'}, 'a2'),
      );
      Object? open;
      server.beforeDelete = () =>
          open = (server.chat['history'] as Map)['currentId'];
      await delete(server, ['a1']);
      check(open).equals('a2');
    },
  );

  test('from 0.10.0 on only what moves is sent, and no open branch', () async {
    final server = _Merges(
      '0.11.4',
      _chat({'u1': null, 'a1': 'u1', 'u2': 'a1', 'a2': 'u2'}, 'a2'),
      messagesInChat: true,
    );
    await delete(server, ['a1']);
    final sent = server.saves.single['history'] as Map;
    check(sent.keys).deepEquals(['messages']);
    check((sent['messages'] as Map).keys).deepEquals(['u2']);
  });

  const tools = {
    'u1': null,
    'a1': 'u1',
    'u2': 'a1',
    'a2': 'u2',
    't2': 'a2',
    't3': 't2',
    't4': 't3',
    'u3': 't4',
  };
  // How many deletes it takes, or null for a chat that can't be read again.
  const halfway = [
    ('a question, for want of a read after the move,', tools, ['u2'], null),
    ('a question, though it has moved what follows,', tools, ['u2'], 0),
    ('a question after one tool row', tools, ['u2'], 1),
    ('a question after two', tools, ['u2'], 2),
    ('the answer before a question with tool rows', tools, ['a1', 'u2'], 1),
    ('that answer, later', tools, ['a1', 'u2'], 2),
  ];

  void checkOnlyWhatStays(_Server server, List<String> ids) {
    check(messagesOf(server).keys)
        .unorderedEquals(['u1', if (!ids.contains('a1')) 'a1', 'u3']);
    check((server.chat['history'] as Map)['currentId']).equals('u3');
  }

  /// All that goes with [ids], in the order of the chat: what the outbox names.
  List<String> named(Map<String, String?> parents, List<String> ids) => [
    for (final id in parents.keys)
      if (ids.contains(id) || ids.contains('u2') && 'a2t2t3t4'.contains(id)) id,
  ];

  for (final MapEntry(key: kind, value: serverOf) in servers.entries) {
    test('a server that $kind: a question goes after its tool rows, with no '
        'request more than it takes', () async {
      final once = kind.contains('0.9.6');
      for (final (chat, end) in [
        (tools, 'u3'),
        ({...tools}..remove('u3'), 't4'),
      ]) {
        for (final ids in [
          ['u2'],
          named(chat, ['u2']),
        ]) {
          final server = serverOf(_chat(chat, end));
          await delete(server, ids);
          check(messagesOf(server).keys)
              .unorderedEquals(['u1', 'a1', if (end == 'u3') end]);
          check(server.deletes).deepEquals(once ? ['u2'] : ['t4', 't2', 'u2']);
          if (once) check(server.saves).length.equals(1);
        }
      }
    });

    for (final (what, parents, asked, fails) in halfway) {
      test('a server that $kind, and fails to delete $what: the rest stays '
          'where it was, and the next try finishes it', () async {
        for (final ids in [asked.reversed.toList(), named(parents, asked)]) {
          final server = serverOf(_chat(parents, 'u3'))
            ..failsAfter = fails
            ..readFails = fails == null;
          final failed = await delete(
            server,
            ids,
          ).then((_) => false, onError: (_) => true);
          final left = messagesOf(server);
          if (failed) check(left.keys).contains(asked.first);
          for (final id in left.keys) {
            if (id != 'u3') check(left[id]!['parentId']).equals(parents[id]);
          }
          server
            ..failsAfter = null
            ..readFails = false;
          await delete(server, ids);
          checkOnlyWhatStays(server, asked);
        }
      });
    }
  }

  // A chat that isn't stored here is put back after a refusal, as far as the
  // server still has it.
  for (final MapEntry(key: kind, value: serverOf) in servers.entries.take(4)) {
    for (final (what, parents, ids, fails) in halfway) {
      test('a server that $kind, and refuses to delete $what: the chat shows '
          'what the server still has', () async {
        final server = serverOf(_chat(parents, 'u3'))
          ..failsAfter = fails
          ..readFails = fails == null;
        final messages = [
          for (final (id, message) in [
            for (final id in parents.keys) (id, messagesOf(server)[id]!),
          ])
            ChatMessage(
              id: id,
              role: message['role'] as String,
              content: message['content'] as String,
              timestamp: DateTime.utc(2027),
              metadata: {
                'parentId': message['parentId'],
                'childrenIds': message['childrenIds'],
              },
            ),
        ];
        final ref = ProviderContainer(
          overrides: [
            chatMessagesProvider.overrideWith(() => _Shown(messages)),
            activeConversationProvider.overrideWith(
              () => _Open(
                Conversation(
                  id: 'chat',
                  title: 'Harbour birds',
                  createdAt: DateTime.utc(2027),
                  updatedAt: DateTime.utc(2027),
                  messages: messages,
                ),
              ),
            ),
            apiServiceProvider.overrideWithValue(apiOf(server)),
          ],
        );
        addTearDown(ref.dispose);

        final outcome = await deleteChatMessageGroup(ref, ids);

        final all = messagesOf(server).keys.toSet();
        if (fails != null && fails > 0) {
          check(all.length).isLessThan(parents.length);
        }
        // One write takes the tool rows along before 0.10.0.
        final done =
            kind.contains('0.9.6') && ids.length <= (fails ?? ids.length);
        check(outcome).equals(
          done
              ? ChatMessageDeleteOutcome.deleted
              : ChatMessageDeleteOutcome.persistFailed,
        );
        // The next read opens the chat where it was.
        check((server.chat['history'] as Map)['currentId']).equals('u3');
        final shown = ref.read(chatMessagesProvider);
        check([for (final message in shown) message.id])
            .deepEquals(parents.keys.where(all.contains));
        for (final message in shown) {
          final there = messagesOf(server)[message.id]!;
          check(
            because: message.id,
            message.metadata?['parentId'],
          ).equals(there['parentId']);
          check(
            because: message.id,
            message.metadata?['childrenIds'] as List,
          ).unorderedEquals(there['childrenIds'] as List);
        }
        check(ref.read(activeConversationProvider)?.messages)
            .isNotNull()
            .deepEquals(shown);

        // What is left is found from the messages asked about.
        server
          ..failsAfter = null
          ..readFails = false;
        if (!done) {
          final again = [
            for (final id in ids)
              if (all.contains(id)) id,
          ];
          check(again).isNotEmpty();
          check(await deleteChatMessageGroup(ref, again))
              .equals(ChatMessageDeleteOutcome.deleted);
        }
        checkOnlyWhatStays(server, ids);
      });
    }
  }

  for (final moment in [
    'before the delete',
    'after the delete',
    'as the server is asked for its version',
  ]) {
    test('a branch another device begins $moment stays the open one', () async {
      final server = _Merges(
        '0.14.3',
        _chat({'u1': null, 'a1': 'u1', 'c1': 'u1', 'b1': 'u1'}, 'c1'),
        messagesInChat: false,
      );
      void elsewhere() => server.save({
        'history': {
          'currentId': 'u9',
          'messages': {
            'u9': {
              'id': 'u9',
              'role': 'user',
              'content': 'And the terns?',
              'parentId': 'b1',
              'childrenIds': <String>[],
            },
          },
        },
      });
      switch (moment) {
        case 'before the delete':
          server.beforeDelete = elsewhere;
        case 'after the delete':
          server.afterDelete = elsewhere;
        default:
          server.afterDelete = () => server.asked = elsewhere;
      }
      await delete(server, ['a1']);
      check((server.chat['history'] as Map)['currentId']).equals('u9');
      check(messagesOf(server).keys).unorderedEquals(['u1', 'c1', 'b1', 'u9']);
    });
  }
}
