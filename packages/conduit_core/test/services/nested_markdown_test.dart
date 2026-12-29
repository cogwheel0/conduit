import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/latex_preprocessor.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/notes/utils/note_document_codec.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:conduit_core/utils/streaming_markdown_preparation.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

/// Whoever reads a message's Markdown, each with its own call of the parser.
final Map<String, Object? Function(String text)> _readers = {
  'the stored answer': (text) =>
      renderSemanticMessageBlocks([SemanticTextBlock.openWebUI(text)]),
  'the answer on the phones': (text) {
    final latex = LatexPreprocessor();
    return latex.withCode(
      md.Document(
        extensionSet: conduitGitHubWebExtensionSet,
        blockSyntaxes: const [DetailsBlockSyntax()],
        inlineSyntaxes: [LongAlphanumericRunSyntax()],
        encodeHtml: false,
      ).parse(latex.extract(prepareAssistantMarkdown(text, streaming: false))),
    );
  },
  'the answer on the Mac': (text) => plainMarkdownContentBlocks(
    text,
    streaming: false,
    sourceNumbers: const [1],
  ),
  'the growing answer on the Mac': (text) =>
      StreamingContentBlocks().blocks(text, sourceNumbers: const []),
  'the growing answer on the phones': (text) =>
      StreamingMarkdownPreparationEngine().prepare(
        MarkdownPreparationRequest(
          sessionId: 'a',
          revision: 1,
          expectedBaseRevision: 0,
          content: text,
          streaming: true,
          collectMetrics: false,
        ),
      ),
  'its pieces': assistantContentPieces,
  'its parts': answerParts,
  'without its thinking': withoutThinking,
  'its pictures by name': (text) => picturesByName(text, hidesUnused: true),
  'its pages': answerArtifacts,
  'its speech': extractSentencesForAudio,
  'its copy': (text) => messageCopyTextWithThinking([text]),
  'a note': documentFromMarkdown,
};

void main() {
  test('what is nested more than 128 deep is text to every reader', () {
    for (final (open, close) in [
      ('> ', ''),
      ('- ', ''),
      ('> 1. ', ''),
      ('**a ', ' a**'),
      ('- [a]: ', ''),
    ]) {
      // A definition, a picture and code, for those that only then ask the
      // parser.
      final text =
          '${open * 3000}tide `x`${close * 3000}\n\n'
          '![map][m] [1]\n\n    code\n\n[m]: https://a.example/m.png\n';
      _readers.forEach((name, read) {
        check(because: '$name, $open', () => read(text)).returnsNormally();
      });
    }
  });

  test('a picture has its description as it was written', () {
    final nodes = md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      encodeHtml: false,
    ).parse('![The harbour\'s "old" map, 3 < 4](https://a.example/m.png)');
    showCodeAsWritten(nodes);
    final picture = (nodes.single as md.Element).children!.single as md.Element;
    check(picture.attributes['alt']).equals('The harbour\'s "old" map, 3 < 4');
  });
}
