import 'dart:collection';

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
