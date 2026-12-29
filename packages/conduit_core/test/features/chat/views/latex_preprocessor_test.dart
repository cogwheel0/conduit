import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/latex_preprocessor.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

void main() {
  test('what is no text of its own has its formula as the model wrote it', () {
    for (final (content, attribute, written) in [
      (r'![at $h &lt; 3$ m](https://a.example/x)', 'alt', r'at $h < 3$ m'),
      ('``` \$h\$\nx\n```', 'class', r'language-$h$'),
    ]) {
      final latex = LatexPreprocessor();
      final nodes = latex.withCode(
        md.Document(
          extensionSet: conduitGitHubWebExtensionSet,
          encodeHtml: false,
        ).parse(latex.extract(content)),
      );
      final block = nodes.single as md.Element;
      final element = block.children!.single as md.Element;
      check(because: content, element.attributes[attribute]).equals(written);
    }
  });

  test('a formula in a formula is in its TeX as the model wrote it', () {
    final latex = LatexPreprocessor()..extract(r'$\text{for \(x &lt; 1\)}$');
    check(latex.inlineExpressions.values.last).equals(r'\text{for \(x < 1\)}');
  });
}
