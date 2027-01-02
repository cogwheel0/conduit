import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_inline_diff.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

String _ansi(String code, String text) => '\u001b[${code}m$text\u001b[0m';

/// `tool.complete.inline_diff` as Hermes v0.23.0 renders it
/// (`agent/display.py`): a review header, coloured `a/x → b/x` file
/// headers, hunks, and coloured lines.
final _twoFiles = [
  '  ┊ review diff',
  _ansi('38;2;218;165;32', 'a/src/tide.py → b/src/tide.py'),
  _ansi('38;2;139;134;130', '@@ -3,4 +3,5 @@ def low_tide(hours):'),
  _ansi('38;2;184;134;11', '     start = hours[0]'),
  _ansi('38;2;255;255;255;48;2;119;20;20', '-    return start'),
  _ansi('38;2;255;255;255;48;2;19;87;20', '+    end = hours[-1]'),
  _ansi('38;2;255;255;255;48;2;19;87;20', '+    return (start, end)'),
  _ansi('38;2;184;134;11', '     # done'),
  _ansi('38;2;218;165;32', 'a/docs/notes.md → b/docs/notes.md'),
  _ansi('38;2;139;134;130', '@@ -1,2 +1,2 @@'),
  _ansi('38;2;255;255;255;48;2;119;20;20', '-Low tide at four.'),
  _ansi('38;2;255;255;255;48;2;19;87;20', '+Low tide at five.'),
  _ansi('38;2;184;134;11', ' Bring boots.'),
].join('\n');

ChatStatusUpdate _tool(String diff) => ChatStatusUpdate(
  action: 'hermes_tool_patch',
  done: true,
  items: [hermesInlineDiffItem(sanitizeHermesInlineDiff(diff)!)],
);

void main() {
  group('inline diffs', () {
    test('read files, counts, colours and line numbers', () {
      final diff = parseHermesInlineDiff(_twoFiles)!;

      check(diff.files.map((f) => f.path))
          .deepEquals(['src/tide.py', 'docs/notes.md']);
      check(diff.added).equals(3);
      check(diff.removed).equals(2);
      final tide = diff.files.first;
      check(tide.name).equals('tide.py');
      check(tide.added).equals(2);
      check(tide.removed).equals(1);
      check(
        tide.lines.map((l) => '${l.kind.name} ${l.oldNumber} ${l.newNumber}'),
      ).deepEquals([
        'hunk null null',
        'context 3 3',
        'removed 4 null',
        'added null 4',
        'added null 5',
        'context 5 6',
      ]);
      check(tide.lines[3].text).equals('    end = hours[-1]');
      check(diff.notes).isEmpty();
      check(diff.truncated).isFalse();
    });

    // A hunk heading with an arrow was read as a file header, opening a
    // file named after the heading's end.
    test('read a hunk heading with an arrow as a hunk', () {
      final diff = parseHermesInlineDiff(
        [
          'a/docs/tides.md → b/docs/tides.md',
          '@@ -4,2 +4,2 @@ ## Tide → Moon',
          '-Low at four.',
          '+Low at five.',
          ' Bring boots.',
        ].join('\n'),
      )!;

      final file = diff.files.single;
      check(file.path).equals('docs/tides.md');
      check(
        file.lines.map((l) => '${l.kind.name} ${l.oldNumber} ${l.newNumber}'),
      ).deepEquals([
        'hunk null null',
        'removed 4 null',
        'added null 4',
        'context 5 5',
      ]);
    });

    test('keep what Hermes says it left out', () {
      final text = [
        _ansi('38;2;218;165;32', 'a/big.txt → b/big.txt'),
        '@@ -1,100 +1,100 @@',
        for (var i = 0; i < 3; i++) ...['-old $i', '+new $i'],
        _ansi(
          '38;2;139;134;130',
          '… omitted 42 diff line(s) across 1 additional '
              'file(s)/section(s)',
        ),
      ].join('\n');

      final diff = parseHermesInlineDiff(text)!;
      check(diff.files.single.added).equals(3);
      check(diff.notes.single).startsWith('… omitted 42');
      check(diff.files.single.lines.last.kind)
          .equals(HermesDiffLineKind.note);
    });

    test('read plain unified diffs and deletions', () {
      final diff = parseHermesInlineDiff(
        [
          '--- a/old.txt',
          '+++ /dev/null',
          '@@ -1 +0,0 @@',
          '-gone',
          r'\ No newline at end of file',
        ].join('\n'),
      )!;

      check(diff.files.single.path).equals('old.txt');
      check(diff.files.single.removed).equals(1);
      check(diff.files.single.lines.last.kind)
          .equals(HermesDiffLineKind.note);
    });

    test('a diff without file headers is one unnamed file', () {
      final diff = parseHermesInlineDiff('-a\n+b\n c')!;

      check(diff.files.single.path).isEmpty();
      check(diff.files.single.lines.map((l) => l.oldNumber))
          .deepEquals([null, null, null]);
    });

    // A blank line of the file is a context line holding one space; it
    // vanished, and every later line in its hunk got the wrong number.
    test('keep blank context lines and count them', () {
      final diff = parseHermesInlineDiff(
        [
          'a/notes.md → b/notes.md',
          '@@ -1,4 +1,4 @@',
          ' # Notes',
          ' ',
          '-Colour: teal',
          '+Colour: amber',
          ' Size: small',
        ].join('\n'),
      )!;

      final lines = diff.files.single.lines.skip(1).toList();
      check(lines.map((l) => (l.kind, l.text))).deepEquals([
        (HermesDiffLineKind.context, '# Notes'),
        (HermesDiffLineKind.context, ''),
        (HermesDiffLineKind.removed, 'Colour: teal'),
        (HermesDiffLineKind.added, 'Colour: amber'),
        (HermesDiffLineKind.context, 'Size: small'),
      ]);
      check(lines.map((l) => l.oldNumber)).deepEquals([1, 2, 3, null, 4]);
      check(lines.map((l) => l.newNumber)).deepEquals([1, 2, null, 3, 4]);
    });

    test('a hunk without a file header keeps its line numbers', () {
      final diff = parseHermesInlineDiff('@@ -7,1 +7,1 @@\n-old\n+new')!;

      final lines = diff.files.single.lines;
      check(lines[1].oldNumber).equals(7);
      check(lines[2].newNumber).equals(7);
    });

    // Inside a hunk `--- x` is a removed `-- x` (a SQL comment, say) and
    // `+++ x` an added `++ x`; read as headers, they dropped the change
    // and opened a file that does not exist.
    test('lines inside a hunk are never file headers', () {
      final diff = parseHermesInlineDiff(
        [
          '--- a/query.sql',
          '+++ b/query.sql',
          '@@ -1,2 +1,2 @@',
          '--- old comment',
          '+++ new comment',
          ' SELECT 1;',
          '--- a/next.sql',
          '+++ b/next.sql',
          '@@ -1 +1 @@',
          '-a',
          '+b',
        ].join('\n'),
      )!;

      check(diff.files.map((f) => f.path))
          .deepEquals(['query.sql', 'next.sql']);
      final first = diff.files.first;
      check(first.removed).equals(1);
      check(first.added).equals(1);
      check(first.lines[1].text).equals('-- old comment');
      check(first.lines[2].text).equals('++ new comment');
      check(first.lines[3].oldNumber).equals(2);
    });

    test('a file past the limit is not opened empty', () {
      final diff = parseHermesInlineDiff(
        [
          for (var file = 0; file < 3; file++) ...[
            'a/f$file.txt → b/f$file.txt',
            '+line',
          ],
        ].join('\n'),
        maxFiles: 2,
      )!;

      check(diff.truncated).isTrue();
      check(diff.files.map((f) => f.path)).deepEquals(['f0.txt', 'f1.txt']);
    });

    test('text without changes is no diff', () {
      check(parseHermesInlineDiff('  ┊ review diff\nnothing')).isNull();
      check(parseHermesInlineDiff('')).isNull();
    });

    test('stop at their bounds however much arrives', () {
      final huge = [
        for (var file = 0; file < 200; file++) ...[
          'a/f$file.txt → b/f$file.txt',
          for (var line = 0; line < 50; line++) '+line $line',
        ],
      ].join('\n');

      final diff = parseHermesInlineDiff(huge)!;
      check(diff.truncated).isTrue();
      check(diff.files.length).isLessOrEqual(kMaxHermesInlineDiffFiles);
      check(
        diff.files.fold(0, (sum, f) => sum + f.lines.length),
      ).isLessOrEqual(kMaxHermesInlineDiffLines);
    });
  });

  group('kept diffs', () {
    test('lose colours and secrets but keep their lines', () {
      final safe = sanitizeHermesInlineDiff(
        '${_ansi('31', '-token = synthetic-secret-42')}\r\n+token = env\u0007',
        sensitiveValues: const ['synthetic-secret-42'],
      )!;

      check(safe).equals('-token = [REDACTED]\n+token = env');
    });

    // The diff sanitizer replaced the error sanitizer, which also caught
    // credentials that are not the connection's own.
    test('redact credential values in every form, line by line', () {
      final safe = sanitizeHermesInlineDiff(
        [
          '+password=tool-secret-42',
          '+api_key: tool-secret-43',
          '-Authorization: Basic dG9vbC1zZWNyZXQ=',
          '+headers = {"x": "Bearer tool-secret-44"}',
          ' keep this line',
        ].join('\n'),
      )!;

      check(safe.split('\n')).deepEquals([
        '+password: [REDACTED]',
        '+api_key: [REDACTED]',
        '-Authorization: [REDACTED]',
        '+headers = {"x": "Bearer [REDACTED]"}',
        ' keep this line',
      ]);
    });

    test('redact a secret that colour codes split', () {
      final safe = sanitizeHermesInlineDiff(
        '+token = synthetic-${_ansi('1', 'secret')}-42',
        sensitiveValues: const ['synthetic-secret-42'],
      )!;

      check(safe).equals('+token = [REDACTED]');
    });

    test('are bounded', () {
      final safe = sanitizeHermesInlineDiff('+${'x' * 100000}')!;
      check(safe.runes.length).isLessOrEqual(
        kMaxHermesInlineDiffCharacters + 1,
      );
    });

    // Too long to search for, the secret was left out of the search, and
    // the diff kept it as written.
    test('a secret too long to search for refuses the diff', () {
      final secret = 'k' * 9000;
      check(
        sanitizeHermesInlineDiff(
          '--- a/env\n+++ b/env\n@@ -0,0 +1 @@\n+TOKEN=$secret',
          sensitiveValues: [secret],
        ),
      ).isNull();
      check(
        sanitizeHermesInlineDiff('+x', sensitiveValues: ['short-secret']),
      ).isNotNull();
    });

    // Only whole secrets were looked for: an access header's credential
    // stored without its scheme, or one cookie of several, stayed.
    test('redact the parts of an access header too', () {
      final safe = sanitizeHermesInlineDiff(
        [
          '+key = synthetic-header-token-51',
          '+session = synthetic-cookie-52',
        ].join('\n'),
        sensitiveValues: const [
          'Token synthetic-header-token-51',
          'theme=dark; session=synthetic-cookie-52',
        ],
      )!;

      check(
        safe.split('\n'),
      ).deepEquals(['+key = [REDACTED]', '+session = [REDACTED]']);
    });

    // `abc` of `Token abc` was too short to look for, and showed alone.
    test('a short part of a secret shown alone refuses the diff', () {
      // `+` and `=` open an added line and an assignment's value.
      for (final line in [
        '+key = abc',
        '+theme = "dark"',
        '+key=abc',
        '+abc',
        ' unchanged\n-abc',
      ]) {
        check(
          sanitizeHermesInlineDiff(
            line,
            sensitiveValues: const ['Token abc', 'theme=dark'],
          ),
        ).isNull();
      }
    });

    test('a short part inside a longer word keeps the diff', () {
      check(
        sanitizeHermesInlineDiff(
          '+cabcd = darkness',
          sensitiveValues: const ['Token abc', 'theme=dark'],
        ),
      ).equals('+cabcd = darkness');
      // The whole value is redacted, so its short part shows nowhere.
      check(
        sanitizeHermesInlineDiff(
          '+auth: Token abc',
          sensitiveValues: const ['Token abc'],
        ),
      ).isNotNull().not((it) => it.contains('abc'));
    });

    // The `=` a split leaves of Base64 padding counted as a short part, so
    // any diff with an assignment was refused.
    test('a part that is only `=` is no part of a secret', () {
      for (final secret in [
        'aGFyYm9yOmtlbHA3Nw==',
        'Basic aGFyYm9yOmtlbHA3Nw==',
      ]) {
        check(
          sanitizeHermesInlineDiff('+x = 1', sensitiveValues: [secret]),
        ).equals('+x = 1');
        check(
          sanitizeHermesInlineDiff(
            '+auth = aGFyYm9yOmtlbHA3Nw==',
            sensitiveValues: [secret],
          ),
        ).isNotNull().not((it) => it.contains('aGFyYm9y'));
      }
      // `foobar==` may be a cookie whose value is `=`: nothing to show.
      check(
        sanitizeHermesInlineDiff('+x = 1', sensitiveValues: const ['foobar==']),
      ).equals('+x = 1');
      // A short value of other punctuation is still looked for.
      check(
        sanitizeHermesInlineDiff('+x = !!', sensitiveValues: const ['flag=!!']),
      ).isNull();
    });

    test('a secret with too many parts to search for refuses the diff', () {
      final secret = [for (var i = 0; i < 40; i++) 'part$i=value-$i'].join(';');
      check(
        sanitizeHermesInlineDiff('+x = value-7', sensitiveValues: [secret]),
      ).isNull();
    });

    test('rows stored before the marker are still diffs', () {
      const old = ChatStatusItem(
        title: kHermesInlineDiffTitle,
        // U+FFFD in place of ESC, as earlier versions stored it.
        snippet: '\uFFFD[32m+x\uFFFD[0m',
        presentation: ChatStatusItemPresentation.detail,
      );
      check(isHermesInlineDiffItem(old)).isTrue();
      check(parseHermesInlineDiff(old.snippet!)!.files.single.lines.single.text)
          .equals('x');
      check(
        isHermesInlineDiffItem(
          const ChatStatusItem(title: 'Result', snippet: '+x'),
        ),
      ).isFalse();
    });
  });

  // Shared with the native iPhone page, which copies the rule: the working
  // directory reaches it only live, never with the block.
  group('shown paths', () {
    final file = jsonDecode(
      File('test/fixtures/transcript/changed_file_path.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final testCase in file['cases'] as List<dynamic>) {
      final shared = testCase as Map<String, dynamic>;
      test(shared['name'] as String, () {
        check(
          hermesDiffDisplayPath(
            shared['path'] as String,
            workingDirectory: shared['workingDirectory'] as String?,
          ),
        ).equals(shared['expected'] as String);
      });
    }
  });

  group('changed files of a reply', () {
    test('merge every edit of a file in first-changed order', () {
      final files = hermesChangedFiles([
        _tool(_twoFiles),
        const ChatStatusUpdate(action: 'hermes_tool_terminal', done: true),
        _tool('a/src/tide.py → b/src/tide.py\n@@ -9 +9 @@\n-a\n+b'),
      ]);

      check(files.map((f) => f.path))
          .deepEquals(['src/tide.py', 'docs/notes.md']);
      check(files.first.added).equals(3);
      check(files.first.removed).equals(2);
      // A blank note marks where the second edit begins.
      check(
        files.first.lines.where(
          (l) => l.kind == HermesDiffLineKind.note && l.text.isEmpty,
        ),
      ).length.equals(1);
    });

    // The file bound was checked only after a whole edit, and later edits
    // of a file were added to it without a bound.
    test('stay within their bounds however many edits a reply makes', () {
      String files(int from, int count) => [
        for (var file = from; file < from + count; file++) ...[
          'a/f$file.txt → b/f$file.txt',
          '+line',
        ],
      ].join('\n');
      final many = hermesChangedFiles([
        _tool(files(0, kMaxHermesInlineDiffFiles - 1)),
        _tool(files(1000, kMaxHermesInlineDiffFiles)),
      ]);
      check(many).length.equals(kMaxHermesInlineDiffFiles);

      // Four edits of 600 lines: the last fits only in part, its removed
      // lines first.
      final edit = [
        'a/src/tide.py → b/src/tide.py',
        for (var line = 0; line < 300; line++) '-old $line',
        for (var line = 0; line < 300; line++) '+new $line',
      ].join('\n');
      final file = hermesChangedFiles([
        for (var i = 0; i < 4; i++) _tool(edit),
      ]).single;
      check(file.lines.length).equals(kMaxHermesInlineDiffLines);
      check(file.added).isLessThan(file.removed);
      check(file.added).equals(
        file.lines.where((l) => l.kind == HermesDiffLineKind.added).length,
      );
      check(file.removed).equals(
        file.lines.where((l) => l.kind == HermesDiffLineKind.removed).length,
      );
    });

    test('come from a live tool completion', () {
      final message = applyHermesRunEventForTest(
        ChatMessage(
          id: 'a',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2030),
        ),
        HermesToolProgress(
          toolName: 'patch',
          done: true,
          inlineDiff: _twoFiles,
        ),
        runId: 'runtime-1',
      );

      final item = message.statusHistory.single.items.singleWhere(
        isHermesInlineDiffItem,
      );
      check(item.metadata?[kHermesInlineDiffMetadataKey]).equals(true);
      check(item.snippet!).contains('\n');
      check(item.snippet!).not((it) => it.contains('\u001b'));
      check(hermesChangedFiles(message.statusHistory)).length.equals(2);
    });

    List<HermesDiffFile> storedFiles(
      Map<String, dynamic> toolRow, {
      String tool = 'patch',
    }) {
      final messages = hermesMessagesToChatMessages([
        {
          'role': 'assistant',
          'content': '',
          'tool_calls': [
            {
              'id': 'call-1',
              'type': 'function',
              'function': {'name': tool, 'arguments': '{}'},
            },
          ],
        },
        {
          'role': 'tool',
          'tool_call_id': 'call-1',
          'content': '{"success": true}',
          ...toolRow,
        },
        {'role': 'assistant', 'content': 'Done.'},
      ], modelId: 'hermes');
      return hermesChangedFiles(messages.expand((m) => m.statusHistory));
    }

    List<String> storedPaths(Map<String, dynamic> toolRow) => [
      for (final file in storedFiles(toolRow)) file.path,
    ];

    test('a stored diff loses the connection\'s secrets too', () {
      final messages = hermesMessagesToChatMessages(
        [
          {
            'role': 'assistant',
            'content': '',
            'tool_calls': [
              {
                'id': 'call-1',
                'type': 'function',
                'function': {'name': 'patch', 'arguments': '{}'},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call-1',
            'content': '{"success": true}',
            'inline_diff':
                'a/env → b/env\n@@ -1 +1 @@\n-KEY=old\n'
                '+KEY=synthetic-connection-secret',
          },
        ],
        modelId: 'hermes',
        sensitiveValues: const ['synthetic-connection-secret'],
      );

      final diff = messages
          .expand((m) => m.statusHistory)
          .expand((s) => s.items)
          .singleWhere(isHermesInlineDiffItem)
          .snippet!;
      check(diff).not((it) => it.contains('synthetic-connection-secret'));
      check(diff).contains('+KEY=[REDACTED]');
    });

    test('come from a stored transcript', () {
      // Hermes 0.23 keeps it with the row's display metadata, as JSON.
      check(
        storedPaths({
          'display_metadata': jsonEncode({
            'tool_result_metadata': {'inline_diff': _twoFiles},
          }),
        }),
      ).deepEquals(['src/tide.py', 'docs/notes.md']);
      check(
        storedPaths({
          'display_metadata': {
            'tool_result_metadata': {'inline_diff': _twoFiles},
          },
        }),
      ).deepEquals(['src/tide.py', 'docs/notes.md']);
      // Earlier rows carried it at the top level.
      check(storedPaths({'inline_diff': _twoFiles}))
          .deepEquals(['src/tide.py', 'docs/notes.md']);
      check(storedPaths({'display_metadata': '{not json'})).isEmpty();
    });

    // Off the Desktop gateway, Hermes 1.0.4 stores an edit's result alone: a
    // patch's with its diff, a written file's with its name.
    test('come from a stored patch\'s own result', () {
      final result = jsonEncode({
        'success': true,
        'diff':
            '--- a//srv/harbour/tides.py\n+++ b//srv/harbour/tides.py\n'
            '@@ -1,2 +1,3 @@\n high = 4\n-low = 1\n+low = 2\n+noon = 3\n',
        'files_modified': ['/srv/harbour/tides.py'],
      });
      // Hermes can add a note for the model after the result.
      for (final stored in [result, '$result\n\n[Notes of /srv/harbour: {a}]']) {
        final file = storedFiles({'content': stored}).single;
        check(file.path).equals('/srv/harbour/tides.py');
        check((file.added, file.removed)).equals((2, 1));
      }
    });

    test('are named where only their names are stored', () {
      List<HermesDiffFile> written(Map<String, Object?> result) => storedFiles({
        'content': jsonEncode(result),
      }, tool: 'write_file');

      final file = written({
        'bytes_written': 12,
        'files_modified': ['/srv/harbour/notes.md'],
      }).single;
      check(file.path).equals('/srv/harbour/notes.md');
      check(file.lines).isEmpty();
      check(written({'bytes_written': 12, 'resolved_path': '/srv/a.md'}).single)
          .has((file) => file.path, 'path')
          .equals('/srv/a.md');

      check(
        written({
          'error': 'Refusing to overwrite /srv/a.md',
          'files_modified': ['/srv/a.md'],
        }),
        because: 'nothing was written',
      ).isEmpty();
      check(
        storedFiles({
          'content': jsonEncode({
            'success': true,
            'no_change': true,
            'files_modified': ['/srv/a.md'],
          }),
        }),
        because: 'the edit was there already',
      ).isEmpty();
      check(
        storedFiles({
          'content': jsonEncode({
            'files_modified': ['/srv/a.md'],
          }),
        }, tool: 'read_file'),
        because: 'another tool\'s words',
      ).isEmpty();
    });

    test('take a later diff into a file that was only named', () {
      final files = hermesChangedFiles([
        ChatStatusUpdate(
          items: [
            hermesChangedPathsItem(['/srv/a.md', '/srv/b.md']),
          ],
        ),
        ChatStatusUpdate(
          items: [
            hermesInlineDiffItem(
              '--- a//srv/a.md\n+++ b//srv/a.md\n@@ -1 +1 @@\n-one\n+two\n',
            ),
          ],
        ),
      ]);
      check(files.map((f) => f.path)).deepEquals(['/srv/a.md', '/srv/b.md']);
      check((files.first.added, files.first.removed)).equals((1, 1));
      check(files.first.lines.first.kind).equals(HermesDiffLineKind.hunk);
    });
  });
}
