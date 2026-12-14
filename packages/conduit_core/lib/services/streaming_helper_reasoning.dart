part of 'streaming_helper.dart';

// Reasoning as a stream shows it: the details block written while it
// streams, and raw reasoning tags rendered in a snapshot.

String _buildStreamingReasoningDetails(
  String reasoningContent, {
  required bool done,
  int duration = 0,
}) {
  final rendered = renderSemanticMessageBlocks([
    SemanticDetailsBlock.reasoning(
      text: reasoningContent,
      done: done,
      duration: '$duration',
    ),
  ]);
  return rendered.isEmpty ? '' : '$rendered\n';
}

/// Whether [text] ends in what may be the start of an HTML entity, such as
/// `&quo` or `&#x2`, that the next snapshot could complete. Ordinary `&`
/// text that cannot become one (`a & b`, `x=1&y=2`) keeps the fast path.
bool _endsInsidePossibleEntity(String text) {
  final tail = text.length > 40 ? text.substring(text.length - 40) : text;
  return _trailingEntityPrefix.hasMatch(tail);
}

final _trailingEntityPrefix = RegExp(
  r'&(?:#[xX]?[0-9A-Fa-f]*|[A-Za-z][A-Za-z0-9]*)?$',
);

/// How often an open reasoning block's collapsed body is re-rendered while it
/// streams.
const Duration _pendingReasoningRefreshInterval = Duration(milliseconds: 500);

/// Result of [_renderRawReasoningEvents]. When the events end inside an
/// unterminated reasoning block, [openPrefix] is the rendered text before that
/// block and [openReasoning] its text so far, so later deltas can keep
/// extending the same block.
typedef _RawReasoningSnapshot = ({
  String content,
  String? openPrefix,
  String? openReasoning,
});

/// Collapses raw reasoning tags inside a terminal content snapshot into
/// rendered reasoning details. Answer text is kept verbatim (snapshot text is
/// never escaped); an unterminated block renders as still thinking. The live
/// snapshot path uses [_renderRawReasoningEvents] with the stream's own
/// splitter so a fragment split at the snapshot boundary is held, not flushed.
@visibleForTesting
String renderRawReasoningTagsInSnapshot(String content) {
  final splitter = StreamingReasoningTagSplitter();
  final events = [...splitter.feed(content), ...splitter.flush()];
  return _renderRawReasoningEvents(
    events,
    insideReasoning: splitter.isInsideReasoning,
  ).content;
}

/// Text events are emitted verbatim; a fragment the splitter still holds is
/// deliberately absent from the result.
_RawReasoningSnapshot _renderRawReasoningEvents(
  List<RawReasoningTagEvent> events, {
  required bool insideReasoning,
}) {
  final buffer = StringBuffer();
  final reasoning = StringBuffer();
  var openBlock = false;
  void closeReasoning({required bool done}) {
    openBlock = false;
    if (done && reasoning.toString().trim().isEmpty) {
      // Mirror the server: a completed block without text is dropped.
      reasoning.clear();
      return;
    }
    final rendered = _buildStreamingReasoningDetails(
      reasoning.toString(),
      done: done,
    );
    final joined = _prependReasoningDetails(buffer.toString(), rendered);
    buffer
      ..clear()
      ..write(joined);
    reasoning.clear();
  }

  for (final event in events) {
    switch (event) {
      case RawReasoningTagText(:final text):
        buffer.write(text);
      case RawReasoningTagReasoning(:final text):
        openBlock = true;
        reasoning.write(text);
      case RawReasoningTagEnd():
        closeReasoning(done: true);
    }
  }
  if (openBlock || insideReasoning) {
    final openPrefix = buffer.toString();
    final openReasoning = reasoning.toString();
    closeReasoning(done: false);
    return (
      content: buffer.toString(),
      openPrefix: openPrefix,
      openReasoning: openReasoning,
    );
  }
  return (content: buffer.toString(), openPrefix: null, openReasoning: null);
}

String _prependReasoningDetails(String prefix, String reasoningDetails) {
  if (prefix.isEmpty || prefix.endsWith('\n')) {
    return '$prefix$reasoningDetails';
  }
  return '$prefix\n$reasoningDetails';
}
