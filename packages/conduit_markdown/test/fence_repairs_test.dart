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

  test('a fence never closed keeps what follows waiting for so long only', () {
    String text(int lines) => '- ```sh\n${'word\n' * lines}';
    expect(stepByStep(text(farthestFence - 2)), isEmpty);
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
    expect(stepByStep(indented(farthestFence - 901)), isEmpty);
    sameAsTheWhole(indented(farthestFence - 900));
    sameAsTheWhole('${indented(150)}End.');
  });
}
