import 'package:conduit_core/features/web_embed/html_tags.dart';
import 'package:test/test.dart';

/// A page the core composes around someone else's: a host page with the other
/// in a frame's `srcdoc`.
final class ComposedPage {
  ComposedPage(this.host) {
    final frame = _frame.firstMatch(host)!;
    sandbox = _attribute(frame[0]!, 'sandbox').split(' ').toSet();
    this.frame = _attribute(frame[0]!, 'srcdoc');
  }

  final String host;
  late final Set<String> sandbox;

  /// The document in the frame.
  late final String frame;

  /// The policies the frame's document carries itself, in order.
  List<String> get policies => _policiesOf(frame);

  /// Checks what keeps the page in its frame to its own scripts: no origin it
  /// shares, no script file but from [hosts], no inline script but by the nonce
  /// or as a handler, and the nonce on every script element.
  void expectOnlyItsScripts({
    List<String> hosts = const [],
    bool handlers = true,
  }) {
    expect(sandbox, isNot(contains('allow-same-origin')));
    expect(sandbox, isNot(contains('allow-top-navigation')));
    // A srcdoc frame is under its host page's policies too, and all count.
    final all = [..._policiesOf(host), ...policies].map(_directives);
    final elements = [
      for (final policy in all)
        ?policy['script-src-elem'] ??
            policy['script-src'] ??
            policy['default-src'],
    ];
    // The nonce lets a script file in from anywhere, so one goes without it.
    final files = elements.where(
      (words) => !words.any((word) => word.startsWith("'nonce-")),
    );
    expect(files, isNotEmpty, reason: 'nothing holds a script file');
    for (final words in files) {
      expect(words.where((word) => !word.startsWith("'")), hosts);
    }
    // `'unsafe-inline'` lets any inline script run, so one goes without it.
    final inline = elements.where((words) => !words.contains("'unsafe-inline'"));
    expect(inline, isNotEmpty, reason: 'nothing holds an inline script');
    for (final words in inline) {
      expect(words, ["'nonce-conduit'", ...hosts]);
    }
    expect(
      all.any((policy) => policy['script-src-attr']?.single == "'none'"),
      !handlers,
    );
    for (final document in [host, frame]) {
      for (final tag in htmlTags(document)) {
        if (tag.name != 'script') continue;
        expect(document.substring(tag.nameEnd), startsWith(' nonce="conduit"'));
      }
    }
  }

  static Map<String, List<String>> _directives(String policy) => {
    for (final directive in policy.split(';'))
      if (directive.trim().split(RegExp(r'\s+'))
          case [final name, ...final words] when name.isNotEmpty)
        name: words,
  };

  static List<String> _policiesOf(String document) => [
    for (final meta in _policy.allMatches(document)) _decoded(meta[1]!),
  ];

  static String _attribute(String tag, String name) =>
      _decoded(RegExp('\\b$name="([^"]*)"').firstMatch(tag)![1]!);

  static String _decoded(String value) => value
      .replaceAll('&#39;', "'")
      .replaceAll('&quot;', '"')
      .replaceAll('&gt;', '>')
      .replaceAll('&lt;', '<')
      .replaceAll('&amp;', '&');

  static final _frame = RegExp(r'<iframe\b[^>]*>');
  static final _policy = RegExp(
    r'<meta http-equiv="Content-Security-Policy"\s+content="([^"]*)"',
  );
}
