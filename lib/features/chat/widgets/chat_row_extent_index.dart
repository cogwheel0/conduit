import 'dart:typed_data';

/// Fenwick sums keep both measured-height updates and range queries O(log n).
/// Recreated only when row identities or layout inputs change.
class RowExtentIndex {
  RowExtentIndex(List<double?> extents)
    : _extents = List<double?>.of(extents),
      _sums = Float64List(extents.length + 1),
      _unknown = Float64List(extents.length + 1) {
    for (var i = 1; i < _sums.length; i++) {
      _sums[i] += extents[i - 1] ?? 0;
      _unknown[i] += extents[i - 1] == null ? 1 : 0;
      final parent = i + (i & -i);
      if (parent < _sums.length) {
        _sums[parent] += _sums[i];
        _unknown[parent] += _unknown[i];
      }
    }
  }

  final List<double?> _extents;
  final Float64List _sums;
  final Float64List _unknown;

  void update(int index, double extent) {
    final previous = _extents[index];
    _extents[index] = extent;
    for (var i = index + 1; i < _sums.length; i += i & -i) {
      _sums[i] += extent - (previous ?? 0);
      if (previous == null) _unknown[i] -= 1;
    }
  }

  double sum(int end) => _prefix(_sums, end);
  double unknownBefore(int end) => _prefix(_unknown, end);

  static double _prefix(Float64List tree, int end) {
    var total = 0.0;
    for (var i = end; i > 0; i -= i & -i) {
      total += tree[i];
    }
    return total;
  }
}
