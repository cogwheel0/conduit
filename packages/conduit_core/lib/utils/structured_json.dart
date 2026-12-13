import 'dart:convert';

const maxStructuredValueDepth = 64;
const maxStructuredValueNodes = 100000;

/// Bound recursion before entering the SDK encoder or deep hashing. Counting
/// occurrences also bounds cycles and repeated references to the same subtree.
bool isBoundedJson(Object? value) {
  var remaining = maxStructuredValueNodes;
  bool visit(Object? item, int depth) {
    if (depth > maxStructuredValueDepth || --remaining < 0) return false;
    if (item == null || item is String || item is bool) return true;
    if (item is num) return item.isFinite;
    if (item is List) {
      for (final child in item) {
        if (!visit(child, depth + 1)) return false;
      }
      return true;
    }
    if (item is Map) {
      for (final entry in item.entries) {
        if (entry.key is! String || !visit(entry.value, depth + 1)) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  return visit(value, 0);
}

/// Reject the field as a whole instead of inventing partial tool inputs.
String? encodeStructuredJson(Object? value) {
  try {
    return isBoundedJson(value) ? jsonEncode(value) : null;
  } catch (_) {
    return null;
  }
}
