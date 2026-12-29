import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

void main() {
  test('only a line that was marked loses its escapes, and once', () {
    for (final (code, written) in [
      ('&#0060;details&gt; a &amp;&amp; b', '<details> a && b'),
      (
        '  &#0060;/details&gt;\n&lt;details&gt;',
        '  </details>\n&lt;details&gt;',
      ),
      // As it was written, beside a tag or alone.
      ('&#0060;details&gt; &amp;lt;details', '<details> &lt;details'),
      ('&amp;#0060;details &amp;lt;', '&#0060;details &lt;'),
      ('a &lt; b &#0060; c', 'a &lt; b &#0060; c'),
      ('&lt;details&gt;', '&lt;details&gt;'),
      // An older answer's own words, which nobody marked.
      ('&#60;details&gt;', '&#60;details&gt;'),
    ]) {
      expect(codeAsWritten(code), written);
    }
  });

  test('a picture has its description as it was written', () {
    for (final (description, shown) in [
      ('The harbour\'s "old" map, 3 < 4', 'The harbour\'s "old" map, 3 < 4'),
      ('`&lt;` or `<`', '&lt; or <'),
      ('`&quot;` and *"tide"*', '&quot; and "tide"'),
      ('a [`>` b](/c) ![`<`](/d)', 'a > b <'),
    ]) {
      final nodes =
          md.Document(
            extensionSet: conduitGitHubWebExtensionSet,
            encodeHtml: false,
          ).parse(
            '![$description](https://a.example/m.png)\n\n![$description][m]\n\n[m]: /m',
          );
      expect(nodes, hasLength(2));
      for (final node in nodes) {
        final picture = (node as md.Element).children!.single as md.Element;
        expect(picture.attributes['alt'], shown);
      }
    }
  });
}
