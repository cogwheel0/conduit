/// Where a message on its way stands, and one written before anything there was
/// known: behind everything.
const int atTheEnd = 1 << 62;

/// [held], newest first, with [unsent] among them, each behind the newest that
/// [at] puts no later than its place, and those written later behind it.
List<T> withUnsent<T extends Object>(
  List<T> held,
  Iterable<({T message, int place})> unsent,
  int Function(T message) at,
) {
  if (unsent.isEmpty) return held;
  final places = Map<T, int>.identity();
  final all = [...held];
  for (final (:message, :place) in unsent) {
    final index = all.indexWhere(
      (other) => (places[other] ?? at(other)) <= place,
    );
    all.insert(index < 0 ? all.length : index, message);
    places[message] = place;
  }
  return all;
}
