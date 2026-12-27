import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/notes/utils/note_document_codec.dart';
import 'package:conduit_core/features/notes/utils/note_kept_text.dart';
import 'package:parchment/parchment.dart';
import 'package:test/test.dart';

/// [source] as stored once [edit] was made in the editor.
String _edited(String source, void Function(ParchmentDocument note) edit) {
  final note = documentFromMarkdown(source);
  edit(note);
  return keepNoteText(source: source, mine: markdownFromDocument(note));
}

/// Where [words] stand in the editor's document, and their end.
int _at(ParchmentDocument note, String words) =>
    note.toPlainText().indexOf(words);
int _after(ParchmentDocument note, String words) =>
    _at(note, words) + words.length;

void main() {
  const notes = {
    'a table': '| a | b |\n|---|---|\n| 1 | 2 |',
    'lines under each other': 'The log\n[10:30]: started\n[11:05]: up\n\nnext',
    'a hard break': 'one  \ntwo',
    'an item of two lines': '- one\n  more\n- two',
    'nested lists': '- a\n  - b\n    - c\n- d',
    'a list from three': '3. a\n4. b',
    'a heading over a line': 'One\n===',
    'indented code': '    x = 1\n    y = 2',
    'code with its language': '```dart\nfinal a = 1;\n\nb\n```',
    'code between tildes': '~~~\na\n~~~',
    'a formula': '\$\$\nx^2\n\$\$',
    'code in a quote': '> ```\n> a\n> ```\n> end',
    'a callout': '> [!note] Tide\n> At noon',
    'emphasis': '*a* _b_ __d__ ***e***',
    'check boxes': '- [x] a\n- [ ] b',
    'many blank lines': 'a\n\n\n\nb',
    'tags': '<details>\n<summary>Log</summary>\n\nAt noon\n</details>',
    'a footnote': 'Tide[^1]\n\n[^1]: At noon',
    'an image': '![Pier](https://example.com/p.png)',
    'line ends of Windows': 'a\r\nb\r\n\r\nc',
  };

  test(
    'a letter typed elsewhere leaves the rest of a note as it was',
    () async {
      final package = await Isolate.resolvePackageUri(
        Uri.parse('package:markdown/markdown.dart'),
      );
      final examples = File.fromUri(
        package!.resolve('../tool/common_mark_tests.json'),
      ).readAsStringSync();
      for (final part in [
        ...notes.values,
        for (final example in jsonDecode(examples) as List)
          (example as Map)['markdown'] as String,
      ]) {
        // The editor itself reads this one wrong: code that begins blank.
        if (part.startsWith('```\n\n')) continue;
        for (final source in [
          '${part.trimRight()}\n\nPierpoint',
          '${part.trimRight()}\n\nPierpoint\n',
          'Pierpoint\n\n$part',
        ]) {
          final stored = _edited(
            source,
            (note) => note.insert(_after(note, 'Pierpoint'), 'x'),
          );
          check(
            because: source,
            stored,
          ).equals(source.replaceFirst('Pierpoint', 'Pierpointx'));
        }
      }
    },
  );

  test('a note that was not edited is stored as it was', () {
    for (final source in notes.values) {
      check(_edited(source, (_) {})).equals(source);
    }
  });

  test('a long note is kept from end to end', () async {
    var source = [
      for (var i = 0; i < 4; i++) ...notes.values,
      for (var i = 0; i < 60; i++) 'Line $i',
      '',
      'Pierpoint',
    ].join('\n\n').replaceAll(RegExp(r'\n\n(?=Line)'), '\n');
    // Read ahead in another isolate, as when the page is shown.
    final page = (source, rewrittenNoteText(source));
    rememberNoteTextPieces(await Isolate.run(() => noteTextPieces(page)));
    // Each save starts from the one before.
    for (final (words, line) in [('Pierpoint', 'x'), ('Line 30', '\nnew')]) {
      final stored = _edited(
        source,
        (note) => note.insert(_after(note, words), line),
      );
      source = source.replaceFirst(words, '$words$line');
      check(stored).equals(source);
    }
  });

  test('an edited line keeps what stands before its words', () {
    for (final (source, words) in [
      (notes['a table']!, '1'),
      (notes['lines under each other']!, 'started'),
      (notes['a hard break']!, 'one'),
      (notes['an item of two lines']!, 'more'),
      (notes['nested lists']!, 'c'),
      (notes['a list from three']!, 'b'),
      (notes['code with its language']!, 'final'),
      (notes['code in a quote']!, 'end'),
      ('> - [x] one\n> - [ ] two', 'two'),
      ('## Log\n\n+ one', 'one'),
    ]) {
      final stored = _edited(
        source,
        (note) => note.insert(_after(note, words), 'x'),
      );
      check(
        because: source,
        stored,
      ).equals(source.replaceFirst(words, '${words}x'));
    }
  });

  test('a new line joins the lines it stands between', () {
    String entered(String source, String after, [String line = '\nnew']) =>
        _edited(source, (note) => note.insert(_after(note, after), line));
    check(entered('a\nb', 'a')).equals('a\nnew\nb');
    // Return pressed twice.
    check(entered('a\nb', 'a', '\n\nnew')).equals('a\n\nnew\nb');
    check(entered('a\n\nb', 'a')).equals('a\n\nnew\n\nb');
    check(entered('a\nb', 'b')).equals('a\nb\n\nnew');
    check(entered(notes['a table']!, '|---|---|', '\n| 0 | 0 |'))
        .equals('| a | b |\n|---|---|\n| 0 | 0 |\n| 1 | 2 |');
    check(entered(notes['nested lists']!, 'b'))
        .equals('- a\n  - b\n  - new\n    - c\n- d');
    check(entered('3. a\n4. b\n\nend', 'b'))
        .equals('3. a\n4. b\n5. new\n\nend');
    check(entered(notes['code with its language']!, 'final a = 1;'))
        .equals('```dart\nfinal a = 1;\nnew\n\nb\n```');
    check(entered('a\n\n```js\nb\n```\n\nc', 'b'))
        .equals('a\n\n```js\nb\nnew\n```\n\nc');
  });

  test('lines taken out, joined or moved leave the others', () {
    void cut(ParchmentDocument note, String words) =>
        note.delete(_at(note, '$words\n'), words.length + 1);
    check(_edited('a\n\nb\nc\nd', (note) => cut(note, 'b')))
        .equals('a\n\nc\nd');
    check(_edited(notes['nested lists']!, (note) => cut(note, 'b')))
        .equals('- a\n    - c\n- d');
    check(_edited('a\n\n```js\nb\nc\n```\n\nd', (note) => cut(note, 'b')))
        .equals('a\n\n```js\nc\n```\n\nd');
    check(
      _edited('| a |\n|---|\n\nHigh\nLow', (note) {
        note.delete(_after(note, 'High'), 1);
      }),
    ).equals('| a |\n|---|\n\nHighLow');
    check(
      _edited('_a_ b\n\nc\n\n- d', (note) {
        cut(note, 'c');
        note.insert(0, 'c\n');
      }),
    ).equals('c\n\n_a_ b\n\n- d');
  });

  test('a line turned into another kind is written so', () {
    String formatted(String source, String words, ParchmentAttribute as) =>
        _edited(source, (note) => note.format(_at(note, words), 1, as));
    const table = '| a |\n|---|\n\n';
    check(formatted('${table}one\n\ntwo', 'one', ParchmentAttribute.h2))
        .equals('$table## one\n\ntwo');
    check(formatted('${table}one\n\ntwo', 'one', ParchmentAttribute.code))
        .equals('$table```\none\n```\n\ntwo');
    check(formatted('one\n\n$table', 'one', ParchmentAttribute.code))
        .equals('```\none\n```\n\n$table');
  });

  test('saved again, nothing changes', () {
    for (final source in notes.values) {
      final once = _edited('$source\n\nend', (note) => note.insert(0, 'x'));
      check(because: source, _edited(once, (_) {})).equals(once);
      check(rewrittenNoteText(once)).equals(
        markdownFromDocument(
          documentFromMarkdown('$source\n\nend')..insert(0, 'x'),
        ).replaceAll(RegExp(r'\n{3,}$'), '\n\n'),
      );
    }
  });
}
