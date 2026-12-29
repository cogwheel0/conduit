import 'package:checks/checks.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart' show farthestFence;
import 'package:test/test.dart';

void main() {
  void isWrittenAnew(String begin) {
    final projector = StructuredOutputStreamingProjector();
    var visible = '';
    final text = StringBuffer(begin);
    var shown = 0;
    for (
      var line = '\n'.allMatches(begin).length;
      line < farthestFence + 50;
      line++
    ) {
      text.write('word\n');
      final blocks = [StructuredOutputTextBlock(text: '$text')];
      switch (projector.project(blocks)) {
        case StructuredOutputStreamingAppend(:final content):
          visible += content;
        case StructuredOutputStreamingReplace(:final content):
          visible = content;
        case null:
          continue;
      }
      shown++;
      // Compared where it can differ, as each one renders the whole.
      if (line % 100 == 0 || line > farthestFence - 5) {
        check(because: 'line $line', visible)
            .equals(renderStructuredOutputBlocks(blocks));
      }
    }
    check(shown).isGreaterThan(farthestFence ~/ 2);
  }

  test('what waited for a fence in vain is written anew', () {
    isWrittenAnew('- ```sh\na < b\n');
    // Tildes can not end the wait, nor put it off.
    isWrittenAnew('- ```sh\na < b\n~~~\n');
  });
}
