import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

void main() {
  /// [text] read line by line; what has no end is left out.
  List<(String, FencedLine)> stepByStep(String text) {
    final reader = FenceReader();
    return [for (final line in text.split('\n')) ...reader.add(line)];
  }

  void sameAsTheWhole(String text) {
    final lines = text.split('\n');
    final whole = readFences(text).lines;
    final read = stepByStep(text);
    expect(read, [
      for (var index = 0; index < read.length; index++)
        (lines[index], whole[index]),
    ], reason: text);
    expect(read, hasLength(lines.length), reason: text);
  }

  test('a fence that can not close the open one leaves its block as it is', () {
    for (final (open, inner, close) in [
      ('````md', '```sh\nls\n```', '````'),
      ('```md', '~~~\nls\n~~~', '```'),
      ('~~~', '```sh\nls\n```', '~~~'),
      ('- ```md', '  ~~~\n  ls\n  ~~~', '  ```'),
      ('- ```md', '~~~\nls\n~~~', '```'),
    ]) {
      sameAsTheWhole('$open\n${'$inner\n' * 3}$close\n\nEnd.');
    }
  });

  group('in the code of a section,', () {
    const example =
        '<details type="tool_calls" name="t" result="a">\n'
        '<summary>x</summary>\n</details>';
    String thinking(String body) =>
        '<details type="reasoning" done="true">\n<summary>T</summary>\n'
        '$body\n</details>\nEnd.';
    String quoted(String text) =>
        text.replaceAll(RegExp('^', multiLine: true), '> ');

    test('an example of one stays code', () {
      for (final body in [
        '```html\n$example\n```\nSo.',
        '```html\nx\n$example\n\n$example\ny\n```\nSo.',
        '```html\n<details>\n$example\n</details>\n```\n$example\nSo.',
        '````md\n```html\n$example\n```\n````\nSo.',
        '~~~\n$example\n~~~\nSo.',
        '- ```html\n${example.replaceAll(RegExp('^', multiLine: true), '  ')}\n  ```\n\nSo.',
        quoted('```html\n$example\n```\nSo.'),
      ]) {
        final text = thinking(body);
        expect(readFences(text).text, text);
        sameAsTheWhole(text);
      }
    });

    test('a fence never closed ends before the next one, or with its own', () {
      for (final (body, mended) in [
        ('```dart\nx\n$example', '```dart\nx\n```\n$example'),
        (
          '```dart\nx\n$example\nThen:\n```py\ny\n```',
          '```dart\nx\n```\n$example\nThen:\n```py\ny\n```',
        ),
        ('```dart\nx', '```dart\nx\n```'),
        (
          quoted('```dart\nx\n$example'),
          '> ```dart\n> x\n&gt; ```\n${quoted(example)}',
        ),
      ]) {
        final text = '${thinking(body)}\n\n```sh\nls\n```\n';
        expect(readFences(text).text, text.replaceFirst(body, mended));
        sameAsTheWhole(text);
      }
    });
  });

  test('a fence never closed keeps what follows waiting for so long only', () {
    String text(int lines) => '- ```sh\n${'word\n' * lines}';
    // Only the words wait, not the fence before them.
    expect(stepByStep(text(farthestFence - 2)), hasLength(1));
    sameAsTheWhole('${text(farthestFence + 10)}End.');
    // One near enough has its say, one farther off none.
    for (final (lines, role) in [
      (farthestFence - 1, FencedLine.nested),
      (farthestFence + 1, FencedLine.none),
    ]) {
      final whole = '${text(lines)}```\n\nx\n\n```sh\ny\n```\nEnd.';
      expect(readFences(whole).lines[1], role);
      sameAsTheWhole(whole);
    }
    // It is counted from the fence, however much of its code came first.
    String indented(int words) =>
        '- ```sh\n${'  code\n' * 900}${'word\n' * words}';
    expect(stepByStep(indented(farthestFence - 901)), hasLength(901));
    sameAsTheWhole(indented(farthestFence - 900));
    sameAsTheWhole('${indented(150)}End.');
  });

  test('a line is followed only so deep into quotes and items', () {
    for (final mark in ['> ', '- ', '1. ']) {
      final scanner = FenceScanner();
      expect(scanner.read('${mark * 100}```'), FenceRole.opening);
      scanner
        ..reset()
        ..read('${mark * 5000}```');
      expect(scanner.fence, isNull);
      expect(scanner.margin.length, lessThan(500));
    }
  });

  test('a line is read a few times at most, however long it waits', () {
    for (final block in [
      '- ```\n',
      '- ```sh\n- ```py\n',
      '    ```\n',
      '1. ```sh\nls\n```\n',
      '1. Run\n   ```sh\n   ls\n2. Then\n',
      '- ````md\nword\n      ```\n',
      'word ```inline``` word\n',
      '<details>\n</details>\n',
      '<details>\n```md\n</details>\n',
      '<details>\n',
    ]) {
      for (final opening in [
        '',
        '```md\n',
        '- ```sh\nword\n',
        '<details>\n```md\n<details>\n',
      ]) {
        final lines = '$opening${block * 500}'.split('\n');
        final reader = FenceReader();
        lines.forEach(reader.add);
        expect(
          reader.linesRead,
          lessThanOrEqualTo(4 * lines.length),
          reason: '$opening$block',
        );
      }
    }
  });
}
