/// An answer's stored Open WebUI message with its text edited, as the web
/// app's response editor saves it.
library;

import 'package:conduit_core/models/chat_comparison.dart'
    show
        kEndUnknownMetadataKey,
        kSettledHereMetadataKey,
        kStoppedHereMetadataKey,
        kWrittenHereMetadataKey;
import 'package:conduit_markdown/conduit_markdown.dart'
    show assistantContentPieces;

/// The text an edit of answer [message] starts from: its words exactly as
/// stored, never as a window draws them (which escapes and links them).
/// With an `output`, its one message item's text; else its `content` without
/// its `<details>` sections ([assistantContentPieces]), or, kept as a list
/// of parts (OpenAI's message form, which a chat imported or written
/// through the server's API may hold), its text parts joined, as a window
/// reads them. Null when its words are split around tool calls
/// ([withEditedAnswerText] edits none of those).
String? editableAnswerText(Map<String, dynamic> message) {
  final output = message['output'];
  if (output is List && output.isNotEmpty) {
    final items = [
      for (final item in output)
        if (item is Map && item['type'] == 'message') item,
    ];
    if (items.length > 1) return null;
    if (items.isEmpty) return '';
    final parts = items.single['content'];
    return parts is List
        ? [
            for (final part in parts)
              if (part is Map && part['text'] is String) part['text'] as String,
          ].join()
        : '';
  }
  final content = message['content'];
  if (content is List) {
    return [
      for (final part in content)
        if (part is Map && part['type'] == 'text' && part['text'] is String)
          part['text'] as String,
    ].join();
  }
  if (content is! String) return '';
  return _withoutBlankEdges(
    [
      for (final piece in assistantContentPieces(content))
        if (!piece.section) piece.source,
    ].join(),
  );
}

/// [text] without the blank lines before it and the blank space after it.
/// Its first line's indentation stays: an indented code block stays one.
String _withoutBlankEdges(String text) {
  final lines = text.trimRight().split('\n');
  var first = 0;
  while (first < lines.length - 1 && lines[first].trim().isEmpty) {
    first++;
  }
  return lines.sublist(first).join('\n');
}

/// [message] with its text replaced by [text], or null when its text cannot
/// be edited as one text: an `output` with more than one message item (text
/// split around tool calls), which the web app edits block by block.
///
/// An answer with an `output` has its one message item rewritten (other
/// items, such as reasoning, kept) and `content` set to the text, as the web
/// app derives it. An answer without one keeps the `<details>` sections of
/// its `content` (reasoning, tool calls) as stored, before the new text.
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
  final kept = old is String
      ? [
          for (final piece in assistantContentPieces(old))
            if (piece.section) piece.source,
        ]
      : const <String>[];
  next['content'] = [...kept, text].join('\n');
  return next;
}

/// [message] without the marks a push reads to keep the server's longer
/// text over an answer stopped or cut off here: an edit is the user's
/// text, and goes as written. An error that only this device knows of
/// ([kEndUnknownMetadataKey]) goes with its mark.
Map<String, dynamic>? withoutRecoveryMarks(Map<String, dynamic>? message) {
  final metadata = message?['metadata'];
  if (message == null || metadata is! Map) return message;
  final rest = <String, dynamic>{
    for (final entry in metadata.entries)
      if (entry.key != kSettledHereMetadataKey &&
          entry.key != kEndUnknownMetadataKey &&
          entry.key != kStoppedHereMetadataKey &&
          entry.key != kWrittenHereMetadataKey)
        '${entry.key}': entry.value,
  };
  if (metadata[kEndUnknownMetadataKey] == true) message.remove('error');
  message.remove('metadata');
  if (rest.isNotEmpty) message['metadata'] = rest;
  return message;
}
