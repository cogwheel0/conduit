part of 'note_editor_permissions_test.dart';

/// The two accounts of one app session; switching the user rebuilds the auth
/// epoch exactly as a real same-server account change does, while the API and
/// database objects stay the same.
class _CurrentUser extends Notifier<User?> {
  @override
  User? build() => _alice;

  void switchTo(User user) => state = user;
}

final _currentUser = NotifierProvider<_CurrentUser, User?>(_CurrentUser.new);

/// Keeps the drain kick a no-op so the queued outbox op stays observable.
class _QuietSyncEngine extends SyncEngine {
  static int restsEnded = 0;
  @override
  Future<void> sendRestingNotes() async => restsEnded++;
  @override
  Future<void> drainNow() async {}
  @override
  Future<void> drainOutbox() async {}
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
  @override
  Future<void> reconcileNow() async {}
}

class _DetailApi extends ApiService {
  _DetailApi({this.detail, this.detailError})
    : super(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  Map<String, dynamic>? detail;
  Object? detailError;
  int updates = 0;
  final accessReads = <String>[];

  /// While set, a detail read stays in flight until the test completes it.
  Completer<Map<String, dynamic>>? heldDetail;

  @override
  Future<Map<String, dynamic>> getNoteForSession(
    String noteId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    accessReads.add(noteId);
    return detail ?? (throw StateError('no detail'));
  }

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    final held = heldDetail;
    if (held != null) return held.future;
    final error = detailError;
    if (error != null) throw error;
    return detail ?? (throw StateError('no detail'));
  }

  @override
  Future<Map<String, dynamic>?> getNoteRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => detail;

  /// File ids whose content was asked for, and the size each could be.
  final fileReads = <String>[];
  final fileReadLimits = <int?>[];

  /// Runs while a file is downloaded; with it the download succeeds.
  void Function()? duringFileRead;

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    fileReads.add(fileId);
    fileReadLimits.add(maxBytes);
    final during = duringFileRead;
    if (during == null) throw StateError('offline');
    during();
    return 'JVBERi0='; // %PDF-
  }

  @override
  Future<Map<String, dynamic>> updateNote(
    String id, {
    String? title,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    Map<String, dynamic>? accessControl,
  }) async {
    updates++;
    throw StateError('the durable path must not call the REST update');
  }
}

class _DelayedNoteDeleter extends NoteDeleter {
  final result = Completer<bool>();
  int calls = 0;
  final ids = <String>[];

  @override
  Future<bool> deleteNote(String id) {
    calls++;
    ids.add(id);
    return result.future;
  }
}

/// Refuses every linked chat, and keeps the links asked for.
class _RefusedLinks extends ConversationSelection {
  final asked = <String>[];

  @override
  Future<SharedLinkOpening> selectLink(
    ChatLink link, {
    ChatOpenAttempt? page,
  }) async {
    asked.add('${link.url}');
    return SharedLinkOpening.unavailable;
  }
}
