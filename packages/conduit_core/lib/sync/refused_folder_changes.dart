import 'package:conduit_core/sync/sync_entity_adapter.dart' show decodeOutboxPayload;
import 'package:conduit_core/auth/sign_in_failure.dart' show mayBeProxyAnswer;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/outbox_drainer.dart' show RefusalUnconfirmed;
import 'package:conduit_core/sync/outbox_op_wait.dart';
import 'package:conduit_core/sync/sync_api_client.dart';

/// What a server refused of a folder: the keys of its project `data` as they
/// were changed here ([Folders.saveProjectDefaults]).
typedef FolderRefusal = ({
  String folderId,
  String name,
  Map<String, dynamic> data,
});

/// Ends a folder change that Open WebUI refused, so that later ones go out: the
/// folder is as the server has it again, but for what still waits here, and the
/// refused words are told with the refusal, as they are kept nowhere else.
class RefusedFolderChanges {
  RefusedFolderChanges({
    required AppDatabase db,
    required FolderLocks locks,
    required SyncApiClient client,
    required Object? Function() session,
    Future<bool> Function()? serverAnswers,
    void Function(FolderRefusal refusal)? tell,
  }) : _db = db,
       _locks = locks,
       _client = client,
       _session = session,
       _serverAnswers = serverAnswers,
       _tell = tell;

  final AppDatabase _db;
  final FolderLocks _locks;
  final SyncApiClient _client;

  /// The account's session in use, null for none.
  final Object? Function() _session;
  final Future<bool> Function()? _serverAnswers;
  final void Function(FolderRefusal refusal)? _tell;

  /// Whether [op] is one that [settle] ends. A folder still to be made has no
  /// copy on the server to go back to.
  static bool ends(OutboxOp op) =>
      op.kind == OutboxKind.folderUpsert.name &&
      !(op.chatId ?? 'local:').startsWith('local:');

  /// Returns once the refused [op] is done with; throws what the drainer tries
  /// again while nothing can be told yet.
  Future<void> settle(OutboxOp op, SyncTerminalException refused) async {
    if (mayBeProxyAnswer(refused.statusCode) &&
        !await (_serverAnswers?.call() ?? Future.value(true))) {
      throw const RefusalUnconfirmed();
    }
    final session = _session();
    final folderId = op.chatId!;
    final data = decodeOutboxPayload(op.payload)['data'];
    // Nothing else is sent this way but whether it is open, which stays as it
    // was chosen here.
    if (data is! Map) return;
    final reads = switch (_client) {
      final FolderReads reads => reads,
      _ => null,
    };
    final there = await reads?.folderData(folderId);
    void requireSession() {
      if (session == null || !identical(_session(), session)) {
        throw const RefusalUnconfirmed();
      }
    }

    requireSession();
    final name = await _locks.runExclusive(
      folderId,
      () => _db.transaction(() async {
        final name = await _db.foldersDao.putServerDataBack(
          folderId,
          there,
          refusedSeq: op.seq,
        );
        // Undone: the change waits for the session in use now.
        requireSession();
        return name;
      }),
    );
    if (name == null || !identical(_session(), session)) return;
    _tell?.call((
      folderId: folderId,
      name: name,
      data: Map<String, dynamic>.from(data),
    ));
  }

  /// Sends again what an earlier version of the app set aside for good.
  Future<void> rearm() async {
    for (final op in await _db.outboxDao.parkedOfKind(
      OutboxKind.folderUpsert,
    )) {
      if (ends(op)) await _db.outboxDao.sendAgain(op.seq);
    }
  }
}
