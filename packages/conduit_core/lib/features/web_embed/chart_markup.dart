/// The inline scripts a chart renderer replays, in document order. Scripts
/// with a source stay in the markup. The host still owns web view isolation.
({String markup, List<String> scripts, bool needsCanvas}) chartMarkup(
  String html,
) {
  final scripts = <String>[];
  final markup = html.replaceAllMapped(_inlineScript, (match) {
    final script = match[1]!.trim();
    if (script.isNotEmpty) scripts.add(script);
    return '';
  });
  return (
    markup: markup,
    scripts: scripts,
    needsCanvas: !_canvas.hasMatch(markup),
  );
}

final _inlineScript = RegExp(
  r'<script(?![^>]*\bsrc\b)[^>]*>([\s\S]*?)<\/script>',
  caseSensitive: false,
);
final _canvas = RegExp(r'<canvas\b', caseSensitive: false);
