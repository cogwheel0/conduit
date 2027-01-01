import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';

import 'package:conduit_core/sync/empty_answers.dart';
import 'package:conduit_core/sync/others_chats.dart' show OthersChat;
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/refused_folder_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';

import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:dio/dio.dart' show DioException;

/// `sync_meta` key for the chat pull watermark (epoch SECONDS). R-09: NEVER
/// read against the note `notes_pull_watermark` (nanoseconds).
const String kChatPullWatermarkKey = 'pull_watermark';

/// [SyncEntityAdapter] for blob-model chats (CDT-RFC-001 Phase 5 seam,
/// extracted alongside [NoteAdapter] from the two real impls).
///
/// Owns `ChatBlobMapper.blobToRows` (the §6.1 round-trip invariant, blob →
/// child rows) entirely inside [mergeServer] via [PullSync]; the blob-vs-flat
/// divergence never reaches the interface. Carries the SECONDS clock unit
/// implicitly via [pullOverlap] + each list item's `updatedAt` + the dedicated
/// [watermarkKey].
///
/// SCOPE: this adapter exposes the GENUINELY-shared chat surface — the main
/// list, full fetch, three-way merge, and outbox push. The chat-only axes
/// (archived sub-loop, folders, createChat crash-heal) are NOT modeled here;
/// they stay in [PullSync.run]'s concrete orchestrator (see the seam caveat in
/// `sync_entity_adapter.dart`). The drainer routes chat push ops through
/// [pushOp]; the engine drives chat PULL through [PullSync.run] (not the
/// generic `runPullFor`) so the archived/folders coupling is preserved.
class ChatAdapter
    implements SyncEntityAdapter, ParkedOpRecovery, ReadsBeforePush {
  ChatAdapter({
    required PullSync pull,
    required PushSync push,
    RefusedChatChanges? refused,
    RefusedFolderChanges? refusedFolders,
  }) : _refusedFolders = refusedFolders,
       _pull = pull,
       _push = push,
       _refused = refused {
    push.onMoveRefused = refused?.moveTeller;
  }

  final PullSync _pull;
  final PushSync _push;
  final RefusedChatChanges? _refused;
  final RefusedFolderChanges? _refusedFolders;

  @override
  String get watermarkKey => kChatPullWatermarkKey;

  /// SECONDS overlap (R-09). NEVER compared to the note overlap.
  @override
  int get pullOverlap => kPullOverlapSeconds;

  @override
  int get listPageSize => kOpenWebUiChatListPageSize;

  @override
  bool get listEnvelopeIsFullRaw => false;

  @override
  bool ownsKind(OutboxKind kind) =>
      kind == OutboxKind.createChat ||
      kind == OutboxKind.updateChat ||
      kind == OutboxKind.deleteChat ||
      kind == OutboxKind.requestCompletion ||
      kind == OutboxKind.deleteMessages ||
      kind.isFolderKind;

  @override
  Future<List<SyncListItem>> getListPage(int page) => _pull.mainListPage(page);

  @override
  Future<Map<String, dynamic>?> fetchRaw(String id) => _pull.fetchChatRaw(id);

  @override
  Future<bool> mergeServer(Map<String, dynamic> raw) =>
      _pull.mergeChatResponseForAdapter(raw);

  @override
  Future<bool> rearmRecoverable({required int nowEpochSeconds}) async {
    await _refusedFolders?.rearm();
    return _push.retryOwnedMessageDeletes();
  }

  /// An update sends the whole history, and a question goes with the words
  /// before it: what others wrote there comes first. One stopped, held or
  /// already with the server is only settled here.
  @override
  Future<bool> readBeforePush(OutboxOp op) async {
    final others = op.chatId == null
        ? OthersChat.no
        : await _pull.dropIfOthers(op.chatId!);
    if (others == OthersChat.dropped) return true;
    return switch ((OutboxKind.fromName(op.kind), op.chatId)) {
      (OutboxKind.requestCompletion, _) when _onlySettles(op) => false,
      // An admin's delete, for one, the server would carry out.
      _ when others == OthersChat.kept => throw const SyncTerminalException(
        statusCode: 400,
        message: 'another person\'s chat',
      ),
      (OutboxKind.updateChat, final id?) => _readBeforeUpdate(op, id),
      (OutboxKind.requestCompletion, final id?) => _refusedIfGone(
        () => _readBeforeAsking(op, id),
      ),
      _ => false,
    };
  }

  /// A question whose save waited for the answer it follows is saved now. The
  /// chat is read first: that says which messages above it the server has.
  Future<bool> _readBeforeAsking(OutboxOp op, String chatId) async {
    final answerId = decodeOutboxPayload(op.payload)['assistantMessageId'];
    if (answerId is! String || !await _push.questionWaits(chatId, answerId)) {
      return _pull.readIfUnread(chatId);
    }
    await _pull.pullChat(chatId);
    await _push.pushWaitingQuestion(chatId, answerId);
    return true;
  }

  Future<bool> _readBeforeUpdate(OutboxOp op, String chatId) {
    Future<bool> read() => _refusedIfGone(() => _pull.readIfUnread(chatId));
    return _refused?.unlessGone(op, read) ?? read();
  }

  /// Runs [ask], in which a read may say that the chat is gone before anything
  /// is sent: that is final, as a refused save is.
  static Future<T> _refusedIfGone<T>(Future<T> Function() ask) async {
    try {
      return await ask();
    } on DioException catch (error) {
      if (!saysChatIsGone(error.response)) rethrow;
      throw chatIsGone;
    }
  }

  static bool _onlySettles(OutboxOp op) {
    final payload = decodeOutboxPayload(op.payload);
    return const ['stopped', 'held', 'submitted']
        .any((mark) => payload[mark] == true);
  }

  @override
  Future<void> pushOp(OutboxOp op) async {
    if (_refusedFolders case final folders?
        when RefusedFolderChanges.ends(op)) {
      try {
        return await _send(op);
      } on SyncTerminalException catch (error) {
        return folders.settle(op, error);
      }
    }
    final refused = _refused;
    final deletes = op.kind == OutboxKind.deleteChat.name;
    if (refused == null ||
        op.chatId == null ||
        !deletes && op.kind != OutboxKind.updateChat.name) {
      return _send(op);
    }
    try {
      await _send(op);
    } on SyncTerminalException catch (error) {
      await (deletes
          ? refused.settleDelete(op, error)
          : refused.settle(op, error));
    }
    if (!deletes) await refused.requireNoDelete(op.chatId!);
  }

  Future<void> _send(OutboxOp op) async {
    final kind = OutboxKind.fromName(op.kind);
    switch (kind) {
      case OutboxKind.createChat:
        final chatId = await _push.pushCreateChat(
          _requiredChatId(op, OutboxKind.createChat),
          contentHash: op.contentHash,
          seq: op.seq,
        );
        // Should it fail, the next op or pull reads it.
        if (chatId != null) {
          await _pull.readIfUnread(chatId).catchError((Object _) => false);
        }
        break;
      case OutboxKind.updateChat:
        await _refusedIfGone(
          () => _push.pushUpdateChat(
            _requiredChatId(op, OutboxKind.updateChat),
            edits: ChatUpdateEdits.decode(op.payload),
            opSeq: op.seq,
          ),
        );
        break;
      case OutboxKind.deleteChat:
        await _push.pushDeleteChat(_requiredChatId(op, OutboxKind.deleteChat));
        break;
      case OutboxKind.deleteMessages:
        final chatId = _requiredChatId(op, OutboxKind.deleteMessages);
        try {
          await _push.pushDeleteMessages(
            chatId,
            deletedMessageIds(op),
            onlyEmpty: deletesOnlyEmpty(op),
          );
        } on DioException catch (error) {
          // Not final, as far as anyone can tell, so it is asked again, but not
          // for ever: parked, it no longer holds up what the chat has to send.
          final status = error.response?.statusCode;
          if (op.attempts + 1 < 5 || (status != 401 && status != 403)) rethrow;
          throw SyncTerminalException(
            statusCode: status,
            message: 'deleteChatMessages refused',
            mayRecover: true,
          );
        }
        break;
      case OutboxKind.folderUpsert:
        final payload = decodeOutboxPayload(op.payload);
        final folderId = op.chatId;
        if (folderId != null && folderId.isNotEmpty) {
          payload['folderId'] = folderId;
        }
        await _push.pushFolderUpsert(payload);
        break;
      case OutboxKind.folderDelete:
        final opChatId = op.chatId;
        final payloadFolderId = decodeOutboxPayload(op.payload)['folderId'];
        final folderId = (opChatId != null && opChatId.isNotEmpty)
            ? opChatId
            : payloadFolderId;
        if (folderId is! String || folderId.isEmpty) {
          throw const SyncTerminalException(
            statusCode: 400,
            message: 'malformed folderDelete payload: folderId',
          );
        }
        await _push.pushFolderDelete(folderId);
        break;
      // requestCompletion is chat-only and IS in [ownsKind], but it has no push
      // handler here — the drainer dispatches it via its RequestCompletionRunner
      // seam BEFORE the adapter loop, so pushOp must never be reached for it.
      // Throw (rather than a silent no-op) so a future reorder that lets it fall
      // through surfaces loudly instead of silently consuming the op as "done"
      // (which would drop the completion with no log).
      case OutboxKind.requestCompletion:
        throw StateError(
          'ChatAdapter.pushOp reached requestCompletion — the drainer must '
          'dispatch it via RequestCompletionRunner before the adapter loop.',
        );
      // Note kinds are not owned by ChatAdapter; null is an unknown/legacy kind.
      case OutboxKind.noteCreate:
      case OutboxKind.noteUpdate:
      case OutboxKind.noteDelete:
      case OutboxKind.notePin:
      case null:
        return;
    }
  }

  String _requiredChatId(OutboxOp op, OutboxKind kind) {
    final chatId = op.chatId;
    if (chatId == null || chatId.isEmpty) {
      throw SyncTerminalException(
        statusCode: 400,
        message:
            'malformed ${kind.name} op: missing chatId '
            '(seq=${op.seq}, payloadLength=${op.payload.length})',
      );
    }
    return chatId;
  }
}
