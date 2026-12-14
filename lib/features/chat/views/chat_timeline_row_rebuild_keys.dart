import 'package:conduit_core/features/chat/views/chat_timeline_render_model.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/widgets.dart' show ObjectKey;

List<Object?> buildChatTimelineRowRebuildKeys({
  required ChatTimelineRenderModel timeline,
  required List<Object?> layoutRows,
  required bool suppressStreamingHaptics,
}) => List<Object?>.unmodifiable([
  for (
    var renderIndex = 0;
    renderIndex < timeline.messageIds.length;
    renderIndex++
  )
    if (timeline.sourceIndexAtRenderIndex(renderIndex) case final sourceIndex?)
      (
        layout: sourceIndex < layoutRows.length
            ? layoutRows[sourceIndex]
            : null,
        message: _messageRebuildKey(timeline.messageAtListIndex(renderIndex)),
        isTail: timeline.tailAssistantRenderIndex == renderIndex,
        suppressStreamingHaptics: suppressStreamingHaptics,
      )
    else
      null,
]);

Object? _messageRebuildKey(ChatMessage? message) {
  if (message == null) return null;
  return message.isStreaming ? ObjectKey(message) : message;
}
