import 'package:flutter/foundation.dart';

@immutable
class ChatTimelineViewportMetrics {
  const ChatTimelineViewportMetrics({
    required this.pixels,
    required this.minScrollExtent,
    required this.maxScrollExtent,
    required this.viewportDimension,
    required this.distanceFromLatest,
    required this.hasRealContentOverflow,
    required this.visibleMessageIds,
  });

  final double pixels;
  final double minScrollExtent;
  final double maxScrollExtent;
  final double viewportDimension;
  final double distanceFromLatest;
  final bool hasRealContentOverflow;
  final List<String> visibleMessageIds;

  bool get isAtLatest => distanceFromLatest <= 1;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is ChatTimelineViewportMetrics &&
            pixels == other.pixels &&
            minScrollExtent == other.minScrollExtent &&
            maxScrollExtent == other.maxScrollExtent &&
            viewportDimension == other.viewportDimension &&
            distanceFromLatest == other.distanceFromLatest &&
            hasRealContentOverflow == other.hasRealContentOverflow &&
            listEquals(visibleMessageIds, other.visibleMessageIds);
  }

  @override
  int get hashCode => Object.hash(
    pixels,
    minScrollExtent,
    maxScrollExtent,
    viewportDimension,
    distanceFromLatest,
    hasRealContentOverflow,
    Object.hashAll(visibleMessageIds),
  );
}
