import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_title_generation.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/utils/looped_chats.dart';
import 'package:test/test.dart';

/// A history of messages `id<parent@time`, the last one shown unless [shown].
Map<String, dynamic> _history(List<String> messages, {String? shown}) {
  final all = <String, Map<String, dynamic>>{};
  for (final message in messages) {
    final [id, parent, time] = message.split(RegExp('[<@]'));
    all[id] = {
      'id': id,
      'parentId': parent.isEmpty ? null : parent,
      'childrenIds': <String>[],
      'role': id.startsWith('q') ? 'user' : 'assistant',
      'content': 'Text of $id',
      'timestamp': int.parse(time),
    };
  }
  for (final message in all.values) {
    (all[message['parentId']]?['childrenIds'] as List?)?.add(message['id']);
  }
  return {'messages': all, 'currentId': shown ?? all.keys.last};
}

Map<String, String?> _parents(Map<String, dynamic> history) => {
  for (final MapEntry(:key, :value) in (history['messages'] as Map).entries)
    '$key': (value as Map)['parentId'] as String?,
};

void main() {
  final saved = (jsonDecode(
    File('test/fixtures/looped_chats.json').readAsStringSync(),
  ) as List).cast<Map<String, dynamic>>();

  group('a chat as an earlier version saved it:', () {
    for (final {
          'name': String name,
          'looped': bool looped,
          'shows': List<dynamic> shows,
          'chat': Map<String, dynamic> chat,
        }
        in saved) {
      test(name, () {
        final response = {'id': 'chat', 'title': 'T', 'chat': chat};
        final messages = (chat['history'] as Map)['messages'] as Map;
        final before = jsonEncode(response);
        check([
          for (final message in parseFullConversationModel(response).messages)
            message.id,
        ]).deepEquals(shows);
        check([
          for (final message in chatTitleRequest(response)!.messages)
            message['content'],
        ]).deepEquals([for (final id in shows) messages[id]['content']]);
        check(identical(chatResponsePutBack(response), response))
            .equals(!looped);
        check(jsonEncode(response)).equals(before);
      });
    }
  });

  test('a question put back is listed under the answer it follows only', () {
    final history = historyPutBack(
      _history(['q1<@1', 'a1<q1@2', 'q2<b2@3', 'a2<q2@4', 'b2<q2@5']),
    );
    check(_parents(history)['q2']).equals('a1');
    final messages = history['messages'] as Map<String, dynamic>;
    check(messages.keys).deepEquals(['q1', 'a1', 'q2', 'a2', 'b2']);
    check((messages['a1'] as Map)['childrenIds'])
        .isA<List>()
        .deepEquals(['q2']);
    check((messages['b2'] as Map)['childrenIds']).isA<List>().isEmpty();
  });

  test('a chat that ends in the loop shows its last answer', () {
    // Open WebUI goes round the loop, and names the question as the end.
    final history = historyPutBack(
      _history([
        'q1<@1', 'a1<q1@2', 'q2<a3@3', 'a2<q2@4', 'q3<a2@5', 'a3<q3@6', //
      ], shown: 'q3'),
    );
    check(_parents(history)['q2']).equals('a1');
    check(history['currentId']).equals('a3');
  });

  test('two questions, each in a loop of its own, are both put back', () {
    final parents = _parents(
      historyPutBack(
        _history([
          'q1<@1', 'a1<q1@2', //
          'q2<b2@3', 'a2<q2@4', 'b2<q2@20',
          'q3<b3@5', 'a3<q3@6', 'b3<q3@10',
        ]),
      ),
    );
    check(parents['q2']).equals('a1');
    check(parents['q3']).equals('a2');
  });

  group('of several answers to the question before', () {
    const messages = [
      'q1<@1', 'a1<q1@2', 'b1<q1@3', //
      'q2<b2@4', 'a2<q2@5', 'b2<q2@6',
    ];

    test('the newest is taken', () {
      check(_parents(historyPutBack(_history(messages)))['q2']).equals('b1');
    });

    test('the one the chat shows is taken', () {
      final history = _history(messages, shown: 'a1');
      check(_parents(historyPutBack(history))['q2']).equals('a1');
    });
  });

  group('stays as it is:', () {
    final chats = {
      'a chat with versions of an answer': _history([
        'q1<@1', 'a1<q1@2', 'b1<q1@9', 'q2<a1@3', 'a2<q2@4', //
      ]),
      'a branch of an edited question': _history([
        'q1<@1', 'a1<q1@2', 'q2<a1@3', 'a2<q2@4', 'qE<a1@5', 'aE<qE@6', //
      ]),
      'a question dated before its answer, in no loop': _history([
        'q1<@1', 'a1<q1@9', 'q2<a1@3', 'a2<q2@4', //
      ]),
      'a loop with two such questions': _history([
        'q1<a2@1', 'a1<q1@9', 'q2<a1@3', 'a2<q2@4', //
      ]),
      'a loop with no such question': _history([
        'q1<a1@5', 'a1<q1@5', //
      ]),
      'a question under itself': _history(['q1<q1@1', 'a1<q1@2']),
    };
    for (final MapEntry(key: name, value: history) in chats.entries) {
      test(name, () {
        final before = jsonEncode(history);
        check(identical(historyPutBack(history), history)).isTrue();
        check(jsonEncode(history)).equals(before);
      });
    }
  });
}
