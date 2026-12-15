import 'dart:collection';

class SettledPreparedMemo {
  SettledPreparedMemo({required int maxEntries, required int maxWeight})
    : _maxEntries = maxEntries,
      _maxWeight = maxWeight;

  final int _maxEntries;
  final int _maxWeight;
  final LinkedHashMap<String, String> _entries =
      LinkedHashMap<String, String>();
  int _weight = 0;

  String? peek(String content) {
    final prepared = _entries.remove(content);
    if (prepared == null) return null;
    _entries[content] = prepared;
    return prepared;
  }

  void memoize(String content, String preparedContent) {
    final entryWeight = content.length + preparedContent.length;
    if (content.isEmpty || entryWeight > _maxWeight) return;

    final previous = _entries.remove(content);
    if (previous != null) {
      _weight -= content.length + previous.length;
    }
    _entries[content] = preparedContent;
    _weight += entryWeight;
    while (_weight > _maxWeight || _entries.length > _maxEntries) {
      final oldestContent = _entries.keys.first;
      final oldestPrepared = _entries.remove(oldestContent);
      if (oldestPrepared == null) break;
      _weight -= oldestContent.length + oldestPrepared.length;
    }
  }

  void clear() {
    _entries.clear();
    _weight = 0;
  }
}
