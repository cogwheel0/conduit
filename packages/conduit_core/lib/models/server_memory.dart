import 'package:meta/meta.dart';

/// A memory row persisted by the OpenWebUI backend.
@immutable
class ServerMemory {
  const ServerMemory({
    required this.id,
    required this.userId,
    required this.content,
    required this.updatedAtEpoch,
    required this.createdAtEpoch,
    this.type,
    this.path,
  });

  /// Open WebUI classification for memories entered by the user.
  static const String userType = 'user';

  /// Open WebUI classification for durable context memories.
  static const String contextType = 'context';

  final String id;
  final String userId;
  final String content;
  final int updatedAtEpoch;
  final int createdAtEpoch;

  /// Server classification, kept verbatim so a value this client does not
  /// know survives a read. Null when the server predates classification;
  /// callers must treat that as unknown rather than reclassifying it.
  final String? type;

  /// Optional slash-separated path assigned by the server, or null.
  final String? path;

  DateTime get updatedAt => _epochToDateTime(updatedAtEpoch);
  DateTime get createdAt => _epochToDateTime(createdAtEpoch);

  factory ServerMemory.fromJson(Map<String, dynamic> json) {
    return ServerMemory(
      id: (json['id'] ?? '').toString(),
      userId: (json['user_id'] ?? '').toString(),
      content: (json['content'] ?? '').toString(),
      updatedAtEpoch: _coerceEpoch(json['updated_at']),
      createdAtEpoch: _coerceEpoch(json['created_at']),
      type: _optionalString(json['type']),
      path: _optionalString(json['path']),
    );
  }
}

String? _optionalString(dynamic value) {
  if (value == null) {
    return null;
  }
  final text = value.toString();
  return text.isEmpty ? null : text;
}

int _coerceEpoch(dynamic value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value) ?? 0;
  }
  return 0;
}

DateTime _epochToDateTime(int value) {
  final milliseconds = value > 1000000000000 ? value : value * 1000;
  return DateTime.fromMillisecondsSinceEpoch(
    milliseconds,
    isUtc: true,
  ).toLocal();
}

/// The server answered its memory list with 404, as Open WebUI does while its
/// administrator has memories turned off (`ENABLE_MEMORIES`); a missing
/// permission is a 403 instead.
final class ServerMemoriesOffException implements Exception {
  const ServerMemoriesOffException();
}
