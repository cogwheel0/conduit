import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:test/test.dart';

void main() {
  group('isRemoteWebEmbedSource', () {
    test('recognizes http, https and protocol-relative URLs', () {
      for (final source in [
        'http://host/page',
        'https://host/page',
        '//host/page',
        '  https://host/page',
        '\n//host/page  ',
      ]) {
        check(because: source, isRemoteWebEmbedSource(source)).isTrue();
      }
    });

    test('treats anything else as inline HTML', () {
      for (final source in ['<p>hi</p>', 'ftp://host', 'host/page', '']) {
        check(because: source, isRemoteWebEmbedSource(source)).isFalse();
      }
    });
  });

  group('resolveRemoteWebEmbedUri', () {
    test('resolves // to https', () {
      check(resolveRemoteWebEmbedUri('//host/page?x=1').toString())
          .equals('https://host/page?x=1');
    });

    test('ignores surrounding whitespace, as the remote check does', () {
      check(resolveRemoteWebEmbedUri('  //host/page').toString())
          .equals('https://host/page');
      check(resolveRemoteWebEmbedUri('  https://host/page \n').toString())
          .equals('https://host/page');
    });

    test('keeps http and https as given', () {
      check(resolveRemoteWebEmbedUri('http://host:8080/a').toString())
          .equals('http://host:8080/a');
    });

    test('is null for inline HTML', () {
      check(resolveRemoteWebEmbedUri('<p>hi</p>')).isNull();
    });

    test('is null when no host is named', () {
      check(resolveRemoteWebEmbedUri('https://')).isNull();
      check(resolveRemoteWebEmbedUri('//')).isNull();
      check(resolveRemoteWebEmbedUri('http:///page')).isNull();
    });
  });

  group('webEmbedPage', () {
    const policy = 'http-equiv="Content-Security-Policy"';

    test('allowing the network, a page carries no policy', () {
      for (final source in ['<p>Tide board</p>', 'https://example.com/cam']) {
        final page = webEmbedPage(source, network: WebEmbedNetwork.allowed)!;
        check(because: source, page).not((it) => it.contains(policy));
        check(
          because: source,
          page,
        ).contains('sandbox="allow-scripts allow-forms allow-popups"');
      }
    });

    test('blocking it, inline HTML may fetch nothing', () {
      final page = webEmbedPage(
        '<p>Tide board</p>',
        network: WebEmbedNetwork.blocked,
      )!;
      check(page)
        ..contains(policy)
        ..contains("default-src 'none'")
        ..contains("connect-src 'none'")
        ..contains('srcdoc="&lt;p&gt;Tide board&lt;/p&gt;"');
    });

    test('blocking it, a web page frames only its own origin', () {
      final page = webEmbedPage(
        '//example.com:8443/cam?view=pier',
        network: WebEmbedNetwork.blocked,
      )!;
      check(page)
        ..contains('frame-src https://example.com:8443;')
        ..contains('src="https://example.com:8443/cam?view=pier"');
    });

    test('inline HTML is given its arguments, unable to close the script', () {
      final page = webEmbedPage(
        '<html><head></head><body></body></html>',
        argsText: '{"note":"</script><b>"}',
        network: WebEmbedNetwork.allowed,
      )!;
      check(page)
        ..contains('window.args = ')
        ..not((it) => it.contains('</script><b>'));
    });

    test('an address that names no page has none', () {
      for (final source in ['https://', '//', 'http:///page']) {
        check(
          because: source,
          webEmbedPage(source, network: WebEmbedNetwork.allowed),
        ).isNull();
      }
    });

    test('an http page differs from the https one only in its address', () {
      for (final network in WebEmbedNetwork.values) {
        final secure = webEmbedPage(
          'https://tides.example:8080/board',
          network: network,
        )!;
        final plain = webEmbedPage(
          'http://tides.example:8080/board',
          network: network,
        )!;
        check(because: '$network', plain).equals(
          secure.replaceAll(
            'https://tides.example:8080',
            'http://tides.example:8080',
          ),
        );
      }
    });
  });

  group('webEmbedBaseUrl', () {
    test('follows the scheme of the address the page frames', () {
      const plain = 'http://embed.conduit.local/';
      const secure = 'https://embed.conduit.local/';
      for (final (source, expected) in [
        ('http://tides.example/board', plain),
        ('  http://192.0.2.7:8080/board \n', plain),
        ('https://tides.example/board', secure),
        ('//tides.example/board', secure),
        ('<p>Tide board</p>', secure),
        // Not an address (isRemoteWebEmbedSource): shown as markup.
        ('HTTP://tides.example/board', secure),
        // No page to show: refused, as by webEmbedPage.
        ('http://', secure),
        ('http:///board', secure),
        ('javascript:alert(1)', secure),
        ('', secure),
      ]) {
        check(because: source, webEmbedBaseUrl(source)).equals(expected);
      }
    });
  });
}
