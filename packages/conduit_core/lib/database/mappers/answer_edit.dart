/// An answer's stored Open WebUI message with its text edited, as the web
/// app's response editor saves it.
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show assistantDetailsSections;

/// [message] with its text replaced by [text], or null when its text cannot
/// be edited as one text: an `output` with more than one message item (text
/// split around tool calls), which the web app edits block by block.
///
/// An answer with an `output` has its one message item rewritten (other
/// items, such as reasoning, kept) and `content` set to the text, as the web
/// app derives it. An answer without one keeps the `<details>` sections of
/// its `content` (reasoning, tool calls), as the renderer finds them, before
/// the new text.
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
  final kept = old is String ? assistantDetailsSections(old) : const <String>[];
  next['content'] = [...kept, text].join('\n');
  return next;
}
