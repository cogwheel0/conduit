import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/text_pace.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

/// [text] up to its [count]th character, as the shared cases count them.
String _first(String text, int count) =>
    String.fromCharCodes(text.runes.take(count));

int _count(String text) => text.runes.length;

void main() {
  final file = jsonDecode(
    File('test/fixtures/text_pace.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  group('as on the Mac, open markup waits:', () {
    for (final it in (file['open'] as List).cast<Map<String, dynamic>>()) {
      test(it['name'], () {
        final text = it['text'] as String;
        check([
          for (var count = 0; count <= _count(text); count++)
            _count(
              _first(
                text,
                count,
              ).substring(0, closedMarkupEnd(_first(text, count))),
            ),
        ]).deepEquals(it['drawn'] as List);
        check(_count(text.substring(0, lastChunkStart(text))))
            .equals(it['chunk'] as int);
      });
    }
  });

  group('as on the Mac:', () {
    for (final it in (file['cases'] as List).cast<Map<String, dynamic>>()) {
      test(it['name'], () {
        final text = it['text'] as String;
        final frame = Duration(microseconds: it['frame'] as int? ?? 16667);
        final ends = it['ends'] as int?;
        String come(Duration now) {
          final last = (it['arrivals'] as List)
              .cast<List<dynamic>>()
              .where((come) => come[0] as int <= now.inMicroseconds / 1000)
              .lastOrNull;
          return _first(text, last?[1] as int? ?? 0);
        }

        final first = come(Duration.zero);
        final pace = TextPace(
          first,
          target: closedMarkupEnd(first),
          now: Duration.zero,
        );
        check([
          for (var count = 1; count <= (it['frames'] as int); count++)
            () {
              final now = frame * count;
              final done = ends != null && ends <= now.inMicroseconds / 1000;
              final shown = done ? text : come(now);
              return _count(
                shown.substring(
                  0,
                  pace.step(
                    shown,
                    target: pace.target(shown, done: done),
                    done: done,
                    now: now,
                    drain: it['awaiting'] == true
                        ? TextPace.drainAwaiting
                        : TextPace.drain,
                  ),
                ),
              );
            }(),
        ]).deepEquals(it['shown'] as List);
      });
    }
  });

  test('of a text as the model wrote it, prices and signs do not wait', () {
    for (final (text, drawn) in [
      (r'It costs $5 or', r'It costs $5 or'),
      (r'From $5 to $', r'From $5 to '),
      (r'So $v = \sq', 'So '),
      (r'So $v = 2$ is', r'So $v = 2$ is'),
      ('Sum:\n\n\$\$\nE = mc', 'Sum:\n\n'),
      ('Sum:\n\n\$\$\nE\n\$\$\n\nis', 'Sum:\n\n\$\$\nE\n\$\$\n\nis'),
      ('If a < b then', 'If a < b then'),
      ('A line<br', 'A line'),
      ('A line<br>and', 'A line<br>and'),
    ]) {
      check(
        because: text,
        text.substring(0, closedMarkupEnd(text, asWritten: true)),
      ).equals(drawn);
    }
  });

  test('another text in its place is there at once', () {
    final pace = TextPace.shownTo('Low water.', 10, now: Duration.zero);
    const other = 'High water comes at six.';
    check(pace.isContinuedBy('Low water. High water.')).isTrue();
    check(pace.isContinuedBy(other)).isFalse();
    pace.reset(other, other.length);
    check(pace.shown).equals(other.length);
  });
}
