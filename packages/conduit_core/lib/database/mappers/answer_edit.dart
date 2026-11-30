/// An answer's stored Open WebUI message with its text edited, as the web
/// app's response editor saves it.
library;

final RegExp _details = RegExp(
  r'<details[\s\S]*?</details>',
  caseSensitive: false,
);

/// Fenced code blocks (to their close, or the end) and inline code spans:
/// a `<details>` written in them is an example, part of the text.
final RegExp _code = RegExp(r'```[\s\S]*?(?:```|$)|`[^`\n]*`');

/// [message] with its text replaced by [text], or null when its text cannot
/// be edited as one text: an `output` with more than one message item (text
/// split around tool calls), which the web app edits block by block.
///
/// An answer with an `output` has its one message item rewritten (other
/// items, such as reasoning, kept) and `content` set to the text, as the web
/// app derives it. An answer without one keeps the `<details>` blocks of its
/// `content` (reasoning, tool calls) before the new text.
Map<String, dynamic>? withEditedAnswerText(
  Map<String, dynamic> message,
  String text,
) {
  final next = Map<String, dynamic>.from(message);
  final output = message['output'];
  if (output is List && output.isNotEmpty) {
    final at = [
      for (var i = 0; i < output.length; i++)
        if (output[i] is Map && (output[i] as Map)['type'] == 'message') i,
    ];
    if (at.length > 1) return null;
    final part = <String, dynamic>{'type': 'output_text', 'text': text};
    final items = List<Object?>.from(output);
    if (at.isEmpty) {
      items.add(<String, dynamic>{
        'type': 'message',
        'role': 'assistant',
        'status': 'completed',
        'content': <Map<String, dynamic>>[part],
      });
    } else {
      final item = output[at.single] as Map;
      items[at.single] = <String, dynamic>{
        for (final e in item.entries) e.key.toString(): e.value,
        'content': <Map<String, dynamic>>[part],
      };
    }
    next['output'] = items;
    next['content'] = text;
    return next;
  }
  final old = message['content'];
  final kept = old is String ? _sections(old) : const <String>[];
  next['content'] = [...kept, text].join('\n');
  return next;
}

/// The `<details>` sections of [content] outside code.
List<String> _sections(String content) {
  final code = [for (final m in _code.allMatches(content)) (m.start, m.end)];
  bool inCode(int at) => code.any((r) => at >= r.$1 && at < r.$2);
  return [
    for (final m in _details.allMatches(content))
      if (!inCode(m.start)) m[0]!,
  ];
}
