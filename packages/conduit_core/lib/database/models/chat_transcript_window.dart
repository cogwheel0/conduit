import '../app_database.dart';

import 'package:meta/meta.dart';

const int kChatTranscriptPageSize = 50;
const int kChatTranscriptMaxTraversalRows = 10000;

@immutable
final class MessageWindowCursor {
  const MessageWindowCursor(this.messageId);

  final String messageId;
}

/// A bounded slice of the active Open WebUI message branch.
///
/// [primaryRows] are the rows that consume page capacity. [rows] additionally
/// contains same-role siblings needed to reconstruct response versions without
/// loading every abandoned branch into memory.
@immutable
final class MessageRowWindow {
  const MessageRowWindow({
    required this.primaryRows,
    required this.rows,
    required this.hasOlder,
    required this.olderCursor,
    this.semanticBoundaryTruncated = false,
  });

  final List<MessageRow> primaryRows;
  final List<MessageRow> rows;
  final bool hasOlder;
  final MessageWindowCursor? olderCursor;
  final bool semanticBoundaryTruncated;
}

/// An in-session viewport anchor.
///
/// Anchors live only in ChatPage's bounded in-memory LRU. They are never
/// serialized to Drift, shared preferences, or secure storage, so changing
/// their coordinate representation does not require a persisted-data
/// migration and cannot reinterpret legacy item-edge fractions.
@immutable
final class ChatScrollAnchor {
  const ChatScrollAnchor({
    required this.messageId,
    required this.offsetWithinMessage,
    this.fractionWithinMessage,
    this.lastMessageId,
    this.continuesIn = const [],
  });

  final String messageId;

  /// The messages that were one with [messageId] as the place was left, in their
  /// order: a place further down than its end is in them.
  final List<String> continuesIn;

  /// Logical pixels from the viewport's top content inset to the top edge of
  /// [messageId]'s own content, under a line with its time: that can come or
  /// go before the place is found again. Negative means the content begins
  /// above that inset; positive means it begins below it.
  final double offsetWithinMessage;

  /// When set, it stands for [offsetWithinMessage]: the inset is this far
  /// through the content's height (0 at its top), whatever height it is
  /// drawn at. A place carried from another rendering of the same message
  /// (the native chat page) lands at the same words this way, not points.
  final double? fractionWithinMessage;

  /// The chat's last message as the place was left. A copy of the chat without
  /// it is an older one, in which the place may not be there yet.
  final String? lastMessageId;

  /// [offsetWithinMessage] for content drawn [height] tall.
  double offsetForContentHeight(double height) =>
      switch (fractionWithinMessage) {
        final fraction? => -fraction * height,
        null => offsetWithinMessage,
      };
}
