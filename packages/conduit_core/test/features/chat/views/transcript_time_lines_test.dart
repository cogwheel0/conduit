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

  final cases = <(String, List<ChatMessage>, List<String>)>[
    ('none', [], []),
    (
      'a chat written in one go has one, at its top',
      [row('u1', '8 09:00'), row('a2', '8 09:00'), row('u3', '8 09:40')],
      ['u1'],
    ),
    (
      'a new day, however short the pause',
      [row('u1', '7 23:58'), row('a2', '7 23:59'), row('u3', '8 00:01')],
      ['u1', 'u3'],
    ),
    (
      'over an hour after the answer was asked for',
      [row('u1', '8 09:00'), row('a2', '8 09:00'), row('u3', '8 10:01')],
      ['u1', 'u3'],
    ),
    (
      'an hour to the minute is no pause',
      [row('u1', '8 09:00'), row('a2', '8 09:00'), row('u3', '8 10:00')],
      ['u1'],
    ),
    (
      'the pause counts from when the answer ended',
      [
        row('u1', '8 09:00'),
        row('a2', '8 09:00', ended: '8 10:30'),
        row('u3', '8 11:00'),
      ],
      ['u1'],
    ),
    (
      'an answer that came long after its question',
      [row('u1', '8 09:00'), row('a2', '8 12:00'), row('u3', '8 12:10')],
      ['u1', 'a2'],
    ),
    (
      'a time that is not known has none, and is passed over',
      [
        row('u1', null),
        row('a2', '8 09:00'),
        row('u3', null),
        row('u5', '8 11:00'),
      ],
      ['a2', 'u5'],
    ),
    (
      'none inside an answer; the next question of that day has it',
      [
        row('u1', '7 23:50'),
        row('a2', '7 23:51'),
        row('u3', '8 01:30', written: 'timer'),
        row('a4', '8 01:30'),
        row('u5', '8 01:40'),
      ],
      ['u1', 'u5'],
    ),
    (
      'a time out of order starts no day again',
      [row('u1', '7 10:00'), row('u2', '8 09:00'), row('u3', '7 09:30')],
      ['u1', 'u2'],
    ),
  ];
  for (final (name, messages, expected) in cases) {
    test(name, () {
      final lines = transcriptTimeLines(messages, now: now);
      check(lines.keys).deepEquals(expected);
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
}
