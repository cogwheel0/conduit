import 'package:conduit_core/features/hermes/utils/hermes_time_parsing.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';

const int kMaxHermesSessionTitleCharacters = 512;

/// The title a session Hermes has not titled is listed under.
const String kHermesUntitledSessionTitle = 'Untitled session';
const int kMaxHermesSessionPreviewCharacters = 4096;
const int kMaxHermesSessionSourceCharacters = 128;

/// Session sources the Hermes API server owns and may add turns to.
const Set<String> kHermesApiOwnedSessionSources = {'api_server', 'bot_room'};

/// Whether a session came from another Hermes surface (CLI, desktop, a
/// messaging platform, cron). Unknown sources count as API-owned so older
/// servers, which do not report one, keep working.
bool isForeignHermesSessionSource(String? source) {
  final normalized = source?.trim().toLowerCase();
  return normalized != null &&
      normalized.isNotEmpty &&
      !kHermesApiOwnedSessionSources.contains(normalized);
}

/// The source Hermes gives the session a scheduled job (cron) starts each
/// time it runs.
const String kHermesScheduledSessionSource = 'cron';

/// Whether a session is the run of a scheduled job.
bool isHermesScheduledSessionSource(String? source) =>
    source?.trim().toLowerCase() == kHermesScheduledSessionSource;

/// [sessions] as the chat list shows them: without the runs of scheduled
/// jobs unless [showScheduled]. A run the user pinned stays.
List<HermesSessionSummary> hermesListedSessions(
  List<HermesSessionSummary> sessions, {
  required bool showScheduled,
}) {
  if (showScheduled) return sessions;
  return [
    for (final session in sessions)
      if (session.pinned || !isHermesScheduledSessionSource(session.source))
        session,
  ];
}

/// What a list names [session]: the title Hermes or the person gave it,
/// else the first line of its preview (a run from cron or Telegram is often
/// untitled). Null with neither: the list's own word for an untitled chat.
String? hermesSessionListTitle(HermesSessionSummary session) {
  final title = session.title.trim();
  if (title.isNotEmpty && title != kHermesUntitledSessionTitle) return title;
  for (final line in (session.preview ?? '').split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

String? hermesSessionRename(String? input) {
  final title = input?.trim();
  return title == null || title.isEmpty ? null : title;
}

/// History edits belong to the app driving the session. The gateway alone
/// keeps the transcript and working directory needed for Undo and Restore.
({bool branch, bool undo, bool rollback, bool export}) hermesSessionAbilities({
  required bool gateway,
  required bool readOnly,
}) => (
  branch: !readOnly,
  undo: gateway && !readOnly,
  rollback: gateway && !readOnly,
  export: gateway,
);

/// Lightweight summary of a Hermes server-side session, for the sessions list.
class HermesSessionSummary {
  const HermesSessionSummary({
    required this.id,
    required this.title,
    this.preview,
    this.source,
    this.updatedAt,
    this.pinned = false,
    this.archived = false,
    this.hidden = false,
    this.unread,
    this.lineageRootId,
  });

  final String id;

  /// Display title; falls back to "Untitled session" when the server has none.
  final String title;

  /// First-line preview of the transcript, when the server provides one.
  final String? preview;

  /// Origin channel (e.g. `telegram`, `cron`, `api_server`).
  final String? source;

  final DateTime? updatedAt;

  /// Kept at the top of the list. Hermes lists pinned sessions however old.
  final bool pinned;

  /// Moved out of the list into the collapsed "Archived" row.
  final bool archived;

  /// Left out of every list; reachable only from Hermes settings.
  final bool hidden;

  /// Has news since it was last read, as the gateway keeps read state
  /// (`last_read_at`). Null when the gateway keeps none: an older one, or
  /// the API server's list.
  final bool? unread;

  /// The session this chat began as, once Hermes compressed it into this
  /// one. An API server answers a chained turn with that id.
  final String? lineageRootId;

  /// Sparse flag patch. Hermes keeps a pinned chat listed even when archived.
  ({bool? pinned, bool? archived, bool? hidden}) flagChange({
    bool? pinned,
    bool? archived,
    bool? hidden,
  }) => (
    pinned: this.pinned && (archived == true || hidden == true)
        ? false
        : pinned,
    archived: archived,
    hidden: hidden,
  );

  HermesSessionSummary copyWith({
    String? title,
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) => HermesSessionSummary(
    id: id,
    title: title ?? this.title,
    preview: preview,
    source: source,
    updatedAt: updatedAt,
    pinned: pinned ?? this.pinned,
    archived: archived ?? this.archived,
    hidden: hidden ?? this.hidden,
    unread: unread ?? this.unread,
    lineageRootId: lineageRootId,
  );

  /// Parses one session object from `GET /api/sessions`, or null when it has no
  /// usable id. Tolerant of the field-name variations across Hermes versions.
  static HermesSessionSummary? fromJson(Map<String, dynamic> json) {
    final id =
        validateHermesOpaqueIdentifier(json['id']) ??
        validateHermesOpaqueIdentifier(json['session_id']);
    if (id == null) return null;

    final rawTitle =
        validateHermesBoundedString(
          json['title'],
          maxCharacters: kMaxHermesSessionTitleCharacters,
        ) ??
        validateHermesBoundedString(
          json['name'],
          maxCharacters: kMaxHermesSessionTitleCharacters,
        );
    final rawPreview = validateHermesBoundedString(
      json['preview'],
      maxCharacters: kMaxHermesSessionPreviewCharacters,
    );

    return HermesSessionSummary(
      id: id,
      title: rawTitle ?? kHermesUntitledSessionTitle,
      preview: rawPreview,
      source: validateHermesBoundedString(
        json['source'],
        maxCharacters: kMaxHermesSessionSourceCharacters,
      ),
      updatedAt: parseHermesTimestamp(
        json['last_active'] ??
            json['updated_at'] ??
            json['updatedAt'] ??
            json['started_at'],
      ),
      pinned: _hermesSessionFlag(json['pinned']),
      archived: _hermesSessionFlag(json['archived']),
      hidden: _hermesSessionFlag(json['hidden']),
      unread: switch (json['unread']) {
        true || 1 => true,
        false || 0 => false,
        _ => null,
      },
      lineageRootId: validateHermesOpaqueIdentifier(json['_lineage_root_id']),
    );
  }
}

/// A sidebar flag: a JSON boolean, or the 0/1 SQLite keeps (the dashboard
/// sends `hidden` that way).
bool _hermesSessionFlag(Object? value) => value == true || value == 1;
