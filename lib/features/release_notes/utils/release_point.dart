import '../../navigation/utils/recency_section_label.dart'
    show capitalizeFirstLetter;

/// What a point says before its first colon, unless that is one of a time or an
/// address, or comes after more than a heading holds.
final _heading = RegExp(r'^[^:：]{1,60}(?!(?<=\d)[:：]\d|://)[:：]');

/// A name such as iPhone, which keeps its small letter.
final _smallName = RegExp(r'^[a-z]+[A-Z]');

/// A point of a release note, split at its heading's colon. Written on after that
/// colon, the text stands by itself here, so it starts with a capital letter.
({String title, String body}) splitReleasePoint(String point) {
  final end = _heading.firstMatch(point)?.end;
  if (end == null) return (title: point, body: '');
  final body = point.substring(end).trim();
  return (
    title: point.substring(0, end - 1).trim(),
    body: _smallName.hasMatch(body) ? body : capitalizeFirstLetter(body),
  );
}
