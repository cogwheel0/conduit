import 'package:flutter/foundation.dart';

@immutable
class ChatRowLayoutMetadata {
  const ChatRowLayoutMetadata({
    required this.messageId,
    required this.displayModelName,
    required this.modelIconUrl,
    required this.versionModelNames,
    required this.versionModelIconUrls,
    required this.isArchivedVariant,
    required this.replacesArchivedAssistant,
    required this.showFollowUps,
    required this.showModelHeader,
    required this.showActionBar,
    required this.groupMessageIds,
    required this.regenerateFrom,
    required this.goesAgain,
    required this.timeLine,
  });

  final String messageId;
  final String? displayModelName;
  final String? modelIconUrl;
  final List<String?> versionModelNames;
  final List<String?> versionModelIconUrls;
  final bool isArchivedVariant;
  final bool replacesArchivedAssistant;
  final bool showFollowUps;

  /// Whether this assistant row paints its own avatar + model name.
  ///
  /// A single Hermes turn lands as several assistant messages, which would
  /// otherwise repeat the same identity header down the transcript. Runs of
  /// consecutive assistant rows sharing one model present as one grouped
  /// response, with only the first row carrying the header.
  final bool showModelHeader;

  /// Whether this assistant row paints the completion action bar.
  ///
  /// The counterpart to [showModelHeader]: the header sits on the first row of
  /// a grouped response and the bar on the last, so one answer shows one of
  /// each. Its actions apply to every row in [groupMessageIds].
  final bool showActionBar;

  /// Every assistant row in this row's grouped response, in display order.
  ///
  /// A single-element list for an ungrouped row, and empty for a row that owns
  /// no response of its own (user turns, archived variants, decision cards).
  final List<String> groupMessageIds;

  /// The row Regenerate and Retry of this one name
  /// ([TranscriptRowLayout.writtenAgainFrom]).
  final String regenerateFrom;

  /// Whether the question it answers can be sent again ([answerGoesAgain]).
  final bool goesAgain;

  /// The time in the line above this row ([transcriptTimeLines]), if any.
  final DateTime? timeLine;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChatRowLayoutMetadata &&
          messageId == other.messageId &&
          displayModelName == other.displayModelName &&
          modelIconUrl == other.modelIconUrl &&
          listEquals(versionModelNames, other.versionModelNames) &&
          listEquals(versionModelIconUrls, other.versionModelIconUrls) &&
          isArchivedVariant == other.isArchivedVariant &&
          replacesArchivedAssistant == other.replacesArchivedAssistant &&
          showFollowUps == other.showFollowUps &&
          showModelHeader == other.showModelHeader &&
          showActionBar == other.showActionBar &&
          listEquals(groupMessageIds, other.groupMessageIds) &&
          regenerateFrom == other.regenerateFrom &&
          goesAgain == other.goesAgain &&
          timeLine == other.timeLine;

  @override
  int get hashCode => Object.hash(
    messageId,
    displayModelName,
    modelIconUrl,
    Object.hashAll(versionModelNames),
    Object.hashAll(versionModelIconUrls),
    isArchivedVariant,
    replacesArchivedAssistant,
    showFollowUps,
    showModelHeader,
    showActionBar,
    Object.hashAll(groupMessageIds),
    regenerateFrom,
    goesAgain,
    timeLine,
  );
}
