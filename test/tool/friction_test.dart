import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/friction.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('friction'));
  tearDown(() => temp.deleteSync(recursive: true));

  final now = DateTime.utc(2026, 12, 10, 12);

  test(
    'a note is one JSON line with the UTC time, the sentence, the commit '
    'and the branch, with whitespace collapsed and the home folder hidden',
    () {
      final line = noteLine(
        note: '  ios build:\n stale codegen in /Users/someone/x  ',
        now: DateTime.utc(2026, 12, 10, 9, 30),
        commit: 'abc123',
        branch: 'tooling/x',
        homes: ['/Users/someone'],
      );
      check(line).not((it) => it.contains('\n'));
      check(jsonDecode(line) as Map<String, dynamic>).deepEquals({
        'time': '2026-12-10T09:30:00.000Z',
        'note': 'ios build: stale codegen in ~/x',
        'commit': 'abc123',
        'branch': 'tooling/x',
      });

      String hidden(String note, String home) =>
          (jsonDecode(
                noteLine(
                  note: note,
                  now: now,
                  commit: '',
                  branch: '',
                  homes: [home, r'C:\Users\other'],
                ),
              ) as Map<String, dynamic>)['note']
              as String;
      check(hidden('in /Users/Some  One/x', '/Users/Some  One'))
          .equals('in ~/x');
      check(
        hidden(r'in c:/users/agent/x and C:\Users\AGENT\y', r'C:\Users\agent'),
      ).equals(r'in ~/x and ~\y');
      check(hidden('in c:/users/AGENT/x', 'C:/Users/agent')).equals('in ~/x');
      check(hidden(r'in C:\Users\other\x', '/home/x')).equals(r'in ~\x');
      check(hidden('in /users/someone/x', '/Users/someone'))
          .equals('in /users/someone/x');

      for (final bad in ['   ', 'x' * (maxNoteLength + 1)]) {
        check(() => noteLine(note: bad, now: now, commit: '', branch: ''))
            .throws<FormatException>();
      }
    },
  );

  test('the log lives under XDG_DATA_HOME, else ~/.local/share, and under '
      'LOCALAPPDATA on Windows; with no home there is no log', () {
    check(
      frictionFile({'XDG_DATA_HOME': '/d', 'HOME': '/h'}, windows: false)?.path,
    ).equals('/d/conduit/friction.jsonl');
    check(frictionFile({'HOME': '/h'}, windows: false)?.path)
        .equals('/h/.local/share/conduit/friction.jsonl');
    check(frictionFile({'LOCALAPPDATA': r'C:\L'}, windows: true)?.path)
        .equals(r'C:\L\conduit\friction.jsonl');
    check(frictionFile({'USERPROFILE': r'C:\U'}, windows: true)?.path)
        .equals(r'C:\U\AppData\Local\conduit\friction.jsonl');
    check(frictionFile({'XDG_DATA_HOME': ''}, windows: false)).isNull();
    check(frictionFile({}, windows: true)).isNull();
  });

  test('appended notes read back; a line it cannot read is skipped', () {
    final file = File('${temp.path}/nested/friction.jsonl');
    String at(int day, String note) => noteLine(
      note: note,
      now: DateTime.utc(2026, 12, day),
      commit: 'c$day',
      branch: 'b',
    );
    appendLine(file, at(1, 'sim: first'));
    file.writeAsStringSync('not json\n', mode: FileMode.append);
    file.writeAsBytesSync([0xff, 0xfe, 10], mode: FileMode.append);
    // A write cut short, with no newline.
    file.writeAsStringSync('{"time":', mode: FileMode.append);
    appendLine(file, at(2, 'sim: second'));

    check(readNotes(file).map((n) => n.note))
        .deepEquals(['sim: first', 'sim: second']);
    check(readNotes(File('${temp.path}/absent.jsonl'))).isEmpty();
  });

  test('the summary keeps the last N days and groups by the words before a '
      'colon, the most frequent topic first and the newest note first', () {
    Note n(int hoursAgo, String note) => (
      time: now.subtract(Duration(hours: hoursAgo)),
      note: note,
      commit: '0123456789abcdef',
      branch: 'main',
    );
    final summary = summarize([
      n(30, 'iOS Build: no settings found'),
      n(2, 'flutter test: hung on start'),
      n(5, 'ios build: stale codegen'),
      n(1, 'the docs skip the toolchain'),
      n(3, 'android foss build without google services: no maps'),
      n(24 * 20, 'ios build: too old to show'),
    ], now: now);

    check(summary.split('\n')).deepEquals([
      '5 notes in the last 14 days, 4 topics.',
      '',
      'ios build (2)',
      '  2026-12-10 07:00  ios build: stale codegen  [main 0123456789]',
      '  2026-12-09 06:00  iOS Build: no settings found  [main 0123456789]',
      '',
      '(no topic) (1)',
      '  2026-12-10 11:00  the docs skip the toolchain  [main 0123456789]',
      '',
      'flutter test (1)',
      '  2026-12-10 10:00  flutter test: hung on start  [main 0123456789]',
      '',
      'android foss build without google services (1)',
      '  2026-12-10 09:00  android foss build without google services: no '
          'maps  [main 0123456789]',
    ]);
    check(summarize([], now: now, days: 3))
        .equals('No friction notes in the last 3 days.');
  });
}
