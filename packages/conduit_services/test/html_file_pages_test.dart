@TestOn('vm')
library;

import 'dart:convert';

import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/html_file_pages.dart';
import 'package:test/test.dart';

void main() {
  final workers = WorkerManager();
  tearDownAll(workers.dispose);

  Future<HtmlFileDocument> page(
    String text, {
    String name = 'tides.html',
    String type = '',
    bool withPage = true,
    String? rule = '',
  }) => htmlFileDocument(
    HtmlFileQuery(
      name: name,
      contentType: type,
      text: text,
      withPage: withPage,
    ),
    workers,
    serverRule: () async => rule ?? (throw StateError('not known')),
  );

  test("the server's rule is asked for a page alone", () async {
    expect(
      await page('notes', name: 'notes.txt', rule: null),
      const HtmlFileDocument(),
    );
    expect(
      (await page('a' * (kHtmlFilePageMaxLength + 1), rule: null)).tooLong,
      isTrue,
    );
    expect((await page('<p>a</p>', withPage: false, rule: null)).html, isNull);
    await expectLater(page('<p>a</p>', rule: null), throwsStateError);
  });

  test('an HTML file is a page that reaches nothing', () async {
    const text = '<h1>High water</h1><a href="https://tides.example">More</a>';
    final file = await page(text);
    expect(file.html, htmlFilePage((html: text, serverRule: '')).document);
    expect(
      (await page(text, rule: "script-src 'none'")).html,
      contains('script-src &amp;#39;none&amp;#39;'),
    );
    expect(file.html, contains("default-src 'none'"));
    expect(file.html, contains('sandbox="allow-scripts'));
    expect(file.html, isNot(contains('allow-same-origin')));
    expect(file.missesParts, isFalse);
    // What a policy leaves open: WebRTC, a script the page adds, a link.
    expect(file.frameScripts, contains('RTCPeerConnection'));
    expect(file.frameScripts, contains("window.open"));
    // Every address is blocked, and none is let through again.
    final rules = (jsonDecode(file.contentRules) as List).cast<Map>();
    expect(
      {for (final rule in rules) (rule['action'] as Map)['type']},
      {'block'},
    );
    expect(
      [for (final rule in rules) (rule['trigger'] as Map)['url-filter']],
      ['^https?://', '^wss?://'],
    );
  });

  test(
    'a page that would load something says that parts are missing',
    () async {
      final file = await page(
        '<script src="https://cdn.example/x.js"></script>',
      );
      expect(file.html, isNotNull);
      expect(file.missesParts, isTrue);
      expect(
        await page(
          '<script src="https://cdn.example/x.js"></script>',
          withPage: false,
        ),
        const HtmlFileDocument(missesParts: true),
      );
    },
  );

  test('by its name or its type; anything else has its source alone', () async {
    expect(
      (await page('<p>', name: 'tides', type: 'text/html')).html,
      isNotNull,
    );
    for (final (name, type) in [
      ('chart.svg', 'image/svg+xml'),
      ('feed.xml', 'application/xml'),
      ('tides.txt', 'text/plain'),
    ]) {
      expect(
        await page('<p>', name: name, type: type),
        const HtmlFileDocument(),
      );
    }
  });

  test('one too long to draw says so', () async {
    expect(
      await page('a' * (kHtmlFilePageMaxLength + 1)),
      const HtmlFileDocument(tooLong: true),
    );
  });
}
