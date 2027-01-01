import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Process-wide memory of measured chat row heights, so a chat that was
/// scrolled before reopens with exact extents instead of estimates.
///
/// Keys carry the message id, a signature of everything in the message that
/// affects its height, the viewport width, and the text scale; any of those
/// changing yields a fresh key, so an entry can never describe a row laid
/// out under different inputs.
class ChatRowExtentMemory {
  ChatRowExtentMemory._();

  static final ChatRowExtentMemory instance = ChatRowExtentMemory._();

  static const int _capacity = 2000;

  final LinkedHashMap<String, double> _extents =
      LinkedHashMap<String, double>();

  static String keyFor({
    required String messageId,
    required int layoutSignature,
    required double viewportWidth,
    required double textScale,
  }) => '$messageId|$layoutSignature|$viewportWidth|$textScale';

  double? lookup(String key) {
    final extent = _extents.remove(key);
    if (extent != null) _extents[key] = extent;
    return extent;
  }

  void record(String key, double extent) {
    _extents.remove(key);
    _extents[key] = extent;
    if (_extents.length > _capacity) _extents.remove(_extents.keys.first);
  }

  @visibleForTesting
  int get debugLength => _extents.length;

  @visibleForTesting
  void debugClear() => _extents.clear();
}

/// Rough height of a chat row in a [viewportWidth]-wide transcript. Only the
/// row's own content feeds in, so the value is O(1) and never changes with
/// scroll position; it stands in until the row is measured.
double estimateChatRowExtent({
  required String text,
  required double viewportWidth,
  double textScale = 1,
  bool isUser = false,
  int attachmentCount = 0,
  int imageCount = 0,
  int followUpCount = 0,
  bool hasTimeLine = false,
}) {
  // ponytail: flat per-kind terms plus body-text lines, as paseo does; code
  // blocks, tables, and markdown structure are not modelled. Refine only if
  // the thumb still drifts.
  // Assistant chrome includes the 16 + 44 pt action row.
  final chrome = isUser ? 56.0 : 100.0;
  final lineHeight = 22.0 * textScale;
  final glyphWidth = 8.0 * textScale;
  const minCharsPerLine = 20.0;
  final charsPerLine = math.max(
    minCharsPerLine,
    (viewportWidth - 96) / glyphWidth,
  );
  final lines = text.isEmpty
      ? 0
      : math.max(1, (text.length / charsPerLine).ceil());
  return chrome +
      lines * lineHeight +
      attachmentCount * 72 +
      imageCount * 220 +
      followUpCount * 44 * textScale +
      (hasTimeLine ? 24 + 16 * textScale : 0);
}
