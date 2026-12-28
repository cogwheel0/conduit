part of 'api_service.dart';

/// Set on a request that takes its JSON as bytes: a page in its place is no
/// answer, as it can be for a file's content.
const _jsonInBytesKey = 'conduit.jsonInBytes';

Options _jsonInBytesOptions() => Options(
  responseType: ResponseType.bytes,
  extra: const {_jsonInBytesKey: true},
);

/// Shared by the base and by the chat/folder mixins.
///
/// Top-level rather than a static on [_ApiServiceBase]: a mixin cannot
/// reach the base's statics unqualified, but every part of this library
/// can see a private top-level function.
List<Map<String, dynamic>> _coerceRawMapList(Object? data) {
  Object? normalized = data;
  if (normalized is String && normalized.isNotEmpty) {
    normalized = jsonDecode(normalized);
  }
  if (normalized is! List) {
    throw FormatException('Expected JSON array response, got $normalized');
  }
  final rows = <Map<String, dynamic>>[];
  for (final item in normalized) {
    if (item is Map<String, dynamic>) {
      rows.add(item);
    } else if (item is Map) {
      rows.add(Map<String, dynamic>.from(item));
    } else {
      throw FormatException('Expected JSON object item, got $item');
    }
  }
  return rows;
}

/// The JSON in a body taken as bytes ([ResponseType.bytes]), or null when
/// it is not JSON; anything else is given back as it is. A change's answer
/// is taken this way: an answer that came is the change's outcome, whatever
/// its body holds.
Object? _jsonInBytes(Object? body) {
  if (body is! List<int>) return body;
  try {
    return jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
}
