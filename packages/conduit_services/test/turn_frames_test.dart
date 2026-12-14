import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/turn_frames.dart';
import 'package:test/test.dart';

import 'support/turn_frames_client.dart';

/// What a session that asked for `turn.delta.append` is sent of each answer.
void main() {
  var seq = 0;
  EventEnvelope envelope(String event, Map<String, dynamic> payload) =>
      EventEnvelope(
        event: event,
        seq: ++seq,
        scope: 'chat-kettle',
        payload: payload,
      );

  group('the cases ios/ConduitProtocol checks too', () {
    final file = jsonDecode(
      File('../conduit_protocol/test/fixtures/turn_frames.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final testCase in (file['cases'] as List).cast<Map>()) {
      test(testCase['name'] as String, () {
        final cursor = TurnFrameCursor();
        final client = TurnFramesClient();
        for (final step in (testCase['steps'] as List).cast<Map>()) {
          final event = step['event'] as String;
          final id = step['messageId'] as String?;
          if (event == ConduitMethods.eventsSubscribe) {
            cursor.clear();
            continue;
          }
          final Map<String, dynamic> payload = switch (event) {
            ConduitEvents.turnDelta => <String, dynamic>{
              'chatId': 'chat-kettle',
              'messageId': id,
              'text': switch (step['wholeUnits']) {
                final List<Object?> units => String.fromCharCodes(
                  units.cast<int>(),
                ),
                _ => step['whole'] as String,
              },
            },
            ConduitEvents.turnBlocks => <String, dynamic>{
              'chatId': 'chat-kettle',
              'messageId': id,
              'blocks': step['whole'],
              'artifacts': const <Object?>[],
            },
            ConduitEvents.turnStarted => <String, dynamic>{
              'chatId': 'chat-kettle',
              'messageId': id,
              'model': 'model-teapot',
              'companionIds': step['companionIds'] ?? const <Object?>[],
            },
            _ => <String, dynamic>{
              'chatId': 'chat-kettle',
              'messageId': id,
              'text': '',
            },
          };
          final sent = cursor.rewrite(envelope(event, payload));
          final wire = jsonDecode(jsonEncode(sent.payload)) as Map;
          client.take(sent.event, wire);
          final description = '$event ${jsonEncode(step['whole'])}';
          switch (event) {
            case ConduitEvents.turnDelta:
              check(wire['text'], because: description).equals('');
              check(
                jsonEncode(wire['append']),
                because: description,
              ).equals(jsonEncode(step['wire']));
              check(
                client.text(id!),
                because: description,
              ).equals(step['held'] ?? step['whole']);
            case ConduitEvents.turnBlocks:
              check(wire['blocks'], because: description).isA<List>().isEmpty();
              check(
                jsonEncode(wire['change']),
                because: description,
              ).equals(jsonEncode(step['wire']));
              check(
                jsonEncode(client.blocks(id!)),
                because: description,
              ).equals(jsonEncode(step['whole']));
            default:
              check(wire, because: '$event goes as it is').deepEquals(payload);
          }
        }
      });
    }
  });

  test('an invented answer, cut at random into frames, rewritten or given a '
      'closing fence now and then, reassembles exactly at every step, and no '
      'frame starts or ends inside a surrogate pair', () {
    const answer =
        'Warm the pot 🫖 first. Café́ au lait, naïvë tea; '
        '👩‍👩‍👧 share 🍵🍵, then 🇮🇳 flags. 日本茶 and चाय.';
    final units = answer.codeUnits;
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final cursor = TurnFrameCursor();
      final client = TurnFramesClient();
      var end = 0;
      while (end < units.length) {
        end = min(units.length, end + 1 + random.nextInt(6));
        // Sometimes the text is replaced by something else for a frame (a
        // rewrite), or ends with a closing fence the next frame no longer
        // has (a parser closing an open code block), then goes on.
        final so = String.fromCharCodes(units.take(end));
        final whole = switch (end < units.length ? random.nextInt(25) : -1) {
          0 => 'Rewritten: $so',
          1 || 2 || 3 => '$so\n```',
          _ => so,
        };
        final sent = cursor.rewrite(
          envelope(ConduitEvents.turnDelta, <String, dynamic>{
            'chatId': 'chat-kettle',
            'messageId': 'answer-$seed',
            'text': whole,
          }),
        );
        final wire = jsonDecode(jsonEncode(sent.payload)) as Map;
        final append = wire['append'] as Map;
        final text = append['text'] as String;
        if (text.isNotEmpty) {
          check(
            _isLowSurrogate(text.codeUnitAt(0)),
            because: 'seed $seed',
          ).isFalse();
          check(
            _isHighSurrogate(text.codeUnitAt(text.length - 1)),
            because: 'seed $seed',
          ).isFalse();
        }
        client.take(ConduitEvents.turnDelta, wire);
        final expected = _isHighSurrogate(whole.codeUnitAt(whole.length - 1))
            ? whole.substring(0, whole.length - 1)
            : whole;
        check(
          client.text('answer-$seed'),
          because: 'seed $seed',
        ).equals(expected);
      }
      check(client.text('answer-$seed')).equals(answer);
    }
  });

  test('anything but a turn frame, and a frame it cannot read, goes as it '
      'is', () {
    final cursor = TurnFrameCursor();
    for (final sent in [
      envelope(ConduitEvents.syncStatus, <String, dynamic>{'n': 1}),
      envelope(ConduitEvents.turnDelta, <String, dynamic>{'n': 2}),
      envelope(ConduitEvents.turnBlocks, <String, dynamic>{'n': 3}),
    ]) {
      check(cursor.rewrite(sent)).equals(sent);
    }
  });
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
