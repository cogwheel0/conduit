import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/features/hermes/utils/hermes_time_parsing.dart';

/// One hit of a Desktop Gateway's full-text session search
/// (`GET /api/sessions/search`): the conversation it found, and the words
/// around the match as the gateway's index produced them.
final class HermesSessionSearchHit {
  const HermesSessionSearchHit({
    required this.sessionId,
    required this.title,
    this.snippet,
    this.updatedAt,
    this.archived = false,
  });

  /// The conversation's live session (the tip of its compression lineage),
  /// the one to open.
  final String sessionId;
  final String title;
  final String? snippet;
  final DateTime? updatedAt;

  /// Whether the conversation is archived, as the gateway says of a hit it
  /// found the session row for.
  final bool archived;

  /// One row of the search's `results`, or null without a usable id.
  static HermesSessionSearchHit? fromJson(Object? json) {
    if (json is! Map) return null;
    final id =
        validateHermesOpaqueIdentifier(json['session_id']) ??
        validateHermesOpaqueIdentifier(json['id']);
    if (id == null) return null;
    final title = validateHermesBoundedString(
      json['title'],
      maxCharacters: 512,
    );
    final snippet = validateHermesBoundedString(
      json['snippet'],
      maxCharacters: 4096,
    );
    final preview = validateHermesBoundedString(
      json['preview'],
      maxCharacters: 4096,
    );
    return HermesSessionSearchHit(
      sessionId: id,
      title: title ?? preview?.split('\n').first ?? '',
      // The gateway's index marks a match `>>>so<<<`; Conduit's search
      // marks it with first-strong isolates, as its own index does.
      // The gateway's words keep their line breaks; a hit shows one line.
      snippet: snippet
          ?.replaceAll('>>>', '\u2068')
          .replaceAll('<<<', '\u2069')
          .replaceAll(RegExp(r'\s+'), ' '),
      updatedAt: parseHermesTimestamp(
        json['last_active'] ?? json['session_started'] ?? json['started_at'],
      ),
      // A JSON boolean, or the 0/1 SQLite keeps, as the session list sends
      // its flags.
      archived: json['archived'] == true || json['archived'] == 1,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HermesSessionSearchHit &&
      other.sessionId == sessionId &&
      other.title == title &&
      other.snippet == snippet &&
      other.updatedAt == updatedAt &&
      other.archived == archived;

  @override
  int get hashCode =>
      Object.hash(sessionId, title, snippet, updatedAt, archived);

  @override
  String toString() => 'HermesSessionSearchHit($sessionId, $title)';
}

/// The gateway has no full-text session search (`/api/sessions/search`
/// answered 404): an older gateway, on which search is not offered.
final class HermesSessionSearchUnavailable implements Exception {
  const HermesSessionSearchUnavailable();
}

/// One file-system checkpoint of a session's working directory
/// (`rollback.list`), newest first.
final class HermesCheckpoint {
  const HermesCheckpoint({
    required this.hash,
    this.timestamp,
    this.message = '',
  });

  /// The checkpoint's commit hash: what a diff or a restore names.
  final String hash;
  final DateTime? timestamp;

  /// Why it was taken, as Hermes wrote it (the tool step before it).
  final String message;

  static HermesCheckpoint? fromJson(Object? json) {
    if (json is! Map) return null;
    final hash = validateHermesOpaqueIdentifier(json['hash']);
    if (hash == null) return null;
    return HermesCheckpoint(
      hash: hash,
      timestamp: parseHermesTimestamp(json['timestamp']),
      message:
          validateHermesBoundedString(json['message'], maxCharacters: 2048) ??
          '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HermesCheckpoint &&
      other.hash == hash &&
      other.timestamp == timestamp &&
      other.message == message;

  @override
  int get hashCode => Object.hash(hash, timestamp, message);

  @override
  String toString() => 'HermesCheckpoint($hash, $message)';
}

/// A session's checkpoints, or that the gateway takes none
/// (`checkpoints.enabled` is off in its config).
final class HermesCheckpoints {
  const HermesCheckpoints({required this.enabled, this.checkpoints = const []});

  final bool enabled;
  final List<HermesCheckpoint> checkpoints;

  /// The most rows kept from one answer.
  static const int maxCheckpoints = 500;

  factory HermesCheckpoints.fromJson(Object? json) {
    if (json is! Map) return const HermesCheckpoints(enabled: false);
    final rows = json['checkpoints'];
    return HermesCheckpoints(
      enabled: json['enabled'] == true,
      checkpoints: [
        if (rows is List)
          for (final row in rows.take(maxCheckpoints))
            ?HermesCheckpoint.fromJson(row),
      ],
    );
  }
}

/// What a restore of a checkpoint would change (`rollback.diff`): the
/// summary of changed files and the diff itself, which Hermes cuts at 4,000
/// characters.
final class HermesCheckpointDiff {
  const HermesCheckpointDiff({this.stat = '', this.diff = ''});

  final String stat;
  final String diff;

  factory HermesCheckpointDiff.fromJson(Object? json) {
    if (json is! Map) return const HermesCheckpointDiff();
    String text(Object? value) =>
        validateHermesBoundedString(
          value,
          maxCharacters: 65536,
          trim: false,
          allowEmpty: true,
        ) ??
        '';
    return HermesCheckpointDiff(
      stat: text(json['stat']),
      diff: text(json['diff']),
    );
  }

  /// The files the diff names, from its summary's ` path | n +-` lines.
  List<String> get files => [
    for (final line in stat.split('\n'))
      if (line.contains('|')) line.substring(0, line.indexOf('|')).trim(),
  ].where((file) => file.isNotEmpty).toList(growable: false);
}

/// How a restore of a checkpoint ended (`rollback.restore`).
final class HermesRestoreResult {
  const HermesRestoreResult({
    required this.success,
    this.error,
    this.restoredFiles = const [],
    this.skippedUserEdits = const [],
    this.historyRemoved = 0,
  });

  final bool success;

  /// Why it failed, as Hermes said.
  final String? error;

  /// The files put back.
  final List<String> restoredFiles;

  /// Files left as they are because they were edited by hand since the
  /// checkpoint (a restore keeps those).
  final List<String> skippedUserEdits;

  /// How many messages the restore also took off the conversation: Hermes
  /// rewinds the turn that made the checkpoint's changes.
  final int historyRemoved;

  factory HermesRestoreResult.fromJson(Object? json) {
    if (json is! Map) {
      return const HermesRestoreResult(success: false);
    }
    List<String> paths(Object? value) => [
      if (value is List)
        for (final item in value.take(1000))
          ?validateHermesBoundedString(item, maxCharacters: 4096),
    ];
    final removed = json['history_removed'];
    return HermesRestoreResult(
      success: json['success'] == true,
      error:
          validateHermesBoundedString(json['error'], maxCharacters: 2048) ??
          validateHermesBoundedString(json['reason'], maxCharacters: 2048),
      restoredFiles: paths(json['restored_files']),
      skippedUserEdits: paths(json['skipped_user_edits']),
      historyRemoved: removed is int && removed > 0 ? removed : 0,
    );
  }
}

/// A read may come from an older window without a connection key. A
/// restore must name the connection on which it was confirmed.
enum HermesRestoreBlocker { missingConnection, changedConnection, readOnly }

HermesRestoreBlocker? hermesRestoreBlocker({
  required String? requested,
  required String current,
  required bool readOnly,
}) {
  if (requested == null) return HermesRestoreBlocker.missingConnection;
  if (requested != current) return HermesRestoreBlocker.changedConnection;
  return readOnly ? HermesRestoreBlocker.readOnly : null;
}

enum HermesRestoredHistory { unchanged, reload, stale }

HermesRestoredHistory hermesRestoredHistory({
  required bool success,
  required int removed,
  required bool sameGateway,
}) {
  if (!success || removed <= 0) return HermesRestoredHistory.unchanged;
  return sameGateway
      ? HermesRestoredHistory.reload
      : HermesRestoredHistory.stale;
}
