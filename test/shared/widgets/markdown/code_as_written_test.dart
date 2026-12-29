import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a code block has its section tags as they were written', () {
    const code = '<details>\na && b\n&lt;details&gt; <details>\n</details>\n';
    String set(String indent, String text) =>
        text.trimRight().split('\n').map((line) => '$indent$line').join('\n');
    for (final answer in [
      'So:\n\n${set('    ', code)}\n\nEnd.',
      '1. So:\n   ```html\n${set('   ', code)}\n   ```\n',
      '```html\n$code```\n',
      '> ~~~\n${set('> ', code)}\n> ~~~\n',
      'So:\n\n${set('\t', code)}\n\nEnd.',
    ]) {
      for (final stored in [
        // Stored in parts, which are escaped, and as plain text.
        renderSemanticMessageBlocks([SemanticTextBlock.openWebUI(answer)]),
        if (answer.startsWith('```')) answer,
      ]) {
        final document = compilePreparedMarkdownSync(
          prepareMarkdownContent(stored, streaming: false),
        );
        final codes = <String>[];
        void visit(CompiledMarkdownNode node) {
          if (node is! CompiledMarkdownElement) return;
          check(node.tag).not((tag) => tag.equals('details'));
          if (node.tag == 'pre') codes.add(node.textContent);
          node.children.forEach(visit);
        }

        document.nodes.forEach(visit);
        check(because: stored, codes).deepEquals([code]);
      }
    }
  });

  test('words right behind code are shown as they were written', () {
    for (final (answer, shown) in [
      ('A `List`<`T`> is it.', 'A List<T> is it.'),
      ('`a`&`b`, `a`&& b', 'a&b, a&& b'),
      ('`a`&lt;', 'a&lt;'),
      ('- `a`>b', 'a>b'),
      ('An open `<b> there', 'An open `<b> there'),
      ('```\n`a`&lt;\n```', '`a`&lt;\n'),
    ]) {
      final document = compilePreparedMarkdownSync(
        prepareMarkdownContent(
          renderSemanticMessageBlocks([SemanticTextBlock.openWebUI(answer)]),
          streaming: false,
        ),
      );
      check(
        because: answer,
        document.nodes.map((node) => node.textContent).join(),
      ).equals(shown);
    }
  });
}
