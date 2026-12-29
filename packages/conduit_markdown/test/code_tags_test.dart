import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

void main() {
  test('only a line that was marked loses its escapes, and once', () {
    for (final (code, written) in [
      ('&#60;details&gt; a &amp;&amp; b', '<details> a && b'),
      ('  &#60;/details&gt;\n&lt;details&gt;', '  </details>\n&lt;details&gt;'),
      // As it was written, beside a tag or alone.
      ('&#60;details&gt; &amp;lt;details', '<details> &lt;details'),
      ('&amp;#60;details &amp;lt;', '&#60;details &lt;'),
      ('a &lt; b &#60; c', 'a &lt; b &#60; c'),
      ('&lt;details&gt;', '&lt;details&gt;'),
    ]) {
      expect(codeAsWritten(code), written);
    }
  });

  test('a page of an answer has its tags as they were written', () {
    final [page] = answerArtifacts(
      '1. So:\n   ```html\n   &#60;details&gt;a&#60;/details&gt;\n   ```',
    );
    expect(page.content, contains('<details>a</details>'));
  });

  test('the text for a plain renderer has the code as it was written', () {
    const text =
        '1. a\n   ```html\n   &#60;details&gt;\n   ```\n\n'
        '# b\n    &#60;details&gt;\n    &lt;details&gt;\n\n&lt;details&gt;';
    expect(
      normalizeTextForPlainMarkdown(text, hasSources: false),
      '1. a\n   ```html\n   <details>\n   ```\n\n'
      '# b\n    <details>\n    &lt;details&gt;\n\n&lt;details&gt;',
    );
  });
}
