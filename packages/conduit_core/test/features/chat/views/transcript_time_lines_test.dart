import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/transcript_time_lines.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime(2026, 11, 8, 18);

  /// `u` a question and `a` an answer, each with its id's number and its time
  /// ("8 09:00", a day of November 2026), or null for one that isn't known.
  ChatMessage row(String id, String? at, {String? ended, String? written}) {
    DateTime time(String of) {
      final [day, hour, minute] = of
          .split(RegExp('[ :]'))
          .map(int.parse)
          .toList();
      return DateTime(2026, 11, day, hour, minute);
    }

    return ChatMessage(
      id: id,
      role: id.startsWith('a') ? 'assistant' : 'user',
      content: 'High water',
      timestamp: at == null ? now : time(at),
      timeUnknown: at == null,
      answerEndedAt: ended == null ? null : time(ended),
      serverWritten: written,
    );
  }

  // `time_lines.json` has the cases; the Mac runs them for a question on its
  // way and for an answer that isn't stored yet.
  final file = File('test/fixtures/transcript/time_lines.json');
  final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
  for (final shared in cases.cast<Map<String, dynamic>>()) {
    test(shared['name'], () {
      final read = DateTime.tryParse(shared['now'] as String? ?? '') ?? now;
      final messages = [
        for (final m in (shared['messages'] as List).cast<Map>())
          ChatMessage(
            id: m['id'] as String,
            role: m['role'] as String,
            content: 'High water',
            timestamp: DateTime.parse(m['at'] as String? ?? '$read'),
            timeUnknown: m['at'] == null,
            answerEndedAt: DateTime.tryParse(m['endedAt'] as String? ?? ''),
            serverWritten: m['serverWritten'] as String?,
          ),
      ];
      final lines = transcriptTimeLines(messages, now: read);
      check(lines.keys).deepEquals((shared['expected'] as List).cast<String>());
      for (final message in messages) {
        if (lines[message.id] case final time?) {
          check(time).equals(message.timestamp);
        }
      }
    });
  }

  test(
    'the first of a part of a chat has none while older ones are missing',
    () {
      final part = [row('u3', '7 09:00'), row('u5', '8 09:00')];
      check(transcriptTimeLines(part, now: now, followsUnloadedRows: true).keys)
          .deepEquals(['u5']);
      final whole = [row('u1', '6 09:00'), ...part];
      check(transcriptTimeLines(whole, now: now).keys)
          .deepEquals(['u1', 'u3', 'u5']);
    },
  );

  test(
    'an older page changes the line of any message, not the first alone',
    () {
      Set<String> changed(
        List<ChatMessage> messages,
        Set<String> older, {
        bool more = true,
      }) => transcriptTimeLinesChanged(
        messages,
        older: older,
        now: now,
        followsUnloadedRows: more,
      );

      // The first goes on with an answer of the day before: its question's is
      // the first of the day.
      final midnight = [
        row('u1', '7 23:50'),
        row('a2', '7 23:59'),
        row('a3', '8 00:01'),
        row('u4', '8 00:05'),
        row('u5', '8 00:06'),
      ];
      check(changed(midnight, {'u1', 'a2'})).deepEquals({'u4'});
      check(changed(midnight, {'u1'}, more: false)).isEmpty();
      check(changed([row('u1', '7 09:00'), row('u3', '8 09:00')], {'u1'}))
          .deepEquals({'u3'});
    },
  );

  test('servers that give no time leave it unknown', () {
    ChatMessage at(int seconds) => row('u1', null).copyWith(
      timeUnknown: false,
      timestamp: DateTime.fromMillisecondsSinceEpoch(seconds * 1000),
    );
    check(knownMessageTime(at(0))).isNull();
    check(knownMessageTime(at(7))).isNull();
    check(knownMessageTime(at(1762590000))).isNotNull();
  });

  test('a stored Open WebUI message says when it was written, or nothing', () {
    Map<String, Object?> stored(String role, Map<String, Object?> rest) => {
      'role': role,
      'content': 'High water',
      ...rest,
    };
    final chat = parseFullConversation({
      'id': 'c1',
      'title': 'Tides',
      'created_at': 1762590000,
      'updated_at': 1762590000,
      'chat': {
        'history': {
          'currentId': 'a2',
          'messages': {
            'u1': stored('user', {
              'id': 'u1',
              'parentId': null,
              'childrenIds': ['a2'],
            }),
            'a2': stored('assistant', {
              'id': 'a2',
              'parentId': 'u1',
              'childrenIds': <String>[],
              'timestamp': 1762590000,
              'meta': {'response_ended_at': 1762594000.5},
            }),
          },
        },
      },
    });
    final [question, answer] = [
      for (final m in chat['messages'] as List)
        ChatMessage.fromJson(m as Map<String, dynamic>),
    ];
    check(knownMessageTime(question)).isNull();
    check(knownMessageTime(answer)!.millisecondsSinceEpoch)
        .equals(1762590000000);
    check(answer.answerEndedAt!.millisecondsSinceEpoch).equals(1762594000500);
  });

  test('a time that no date can hold is not known, and the chat opens', () {
    for (final time in [
      1e100,
      -1e100,
      double.infinity,
      double.nan,
      9223372036854775807,
      -9223372036854775808,
      '9223372036854775807',
      8640000000000001,
      -8640000000001,
    ]) {
      final chat = parseFullConversation({
        'id': 'c1',
        'title': 'Tides',
        'created_at': 1762590000,
        'updated_at': time,
        'chat': {
          'history': {
            'currentId': 'a1',
            'messages': {
              'a1': {
                'id': 'a1',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': 'At six',
                'timestamp': time,
                'meta': {'response_ended_at': time},
              },
            },
          },
        },
      });
      final answer = ChatMessage.fromJson(
        (chat['messages'] as List).single as Map<String, dynamic>,
      );
      check(because: '$time', knownMessageTime(answer)).isNull();
      check(because: '$time', answer.answerEndedAt).isNull();
    }
  });
}
