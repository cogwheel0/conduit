import 'dart:convert';

import 'package:drift/drift.dart';

import '../../features/tether/tether_relay_failure.dart'
    show payloadWithTetherRecord;
import '../../models/chat_comparison.dart'
    show
        kCompletionHeldMetadataKey,
        kEndUnknownMetadataKey,
        kSettledHereMetadataKey;
import '../../models/chat_message.dart'
    show ChatMessageError, kCompletionViaTetherKey;

import '../../services/answer_landing.dart' show savedAnswerFinished;
import '../app_database.dart';
import '../../sync/id_remapper.dart' show kCloneOfKey;
import '../mappers/chat_blob_mapper.dart';
import '../mappers/device_text.dart';
import '../mappers/stored_message_record.dart';
import '../models/chat_transcript_window.dart';
import '../tables/chats.dart';
import '../tables/messages.dart';

part 'messages_dao.g.dart';

/// Message row accessor (CDT-RFC-001 §6, §10.2).
@DriftAccessor(tables: [Messages, Chats])
class MessagesDao extends DatabaseAccessor<AppDatabase>
    with _$MessagesDaoMixin, LastingWatches {
  MessagesDao(super.db);

  static const int _semanticSiblingRowCap = 200;
  static const int _siblingPredicateChunkSize = 200;

  /// WHERE chatId = ? ORDER BY createdAt ASC, orderIndex ASC. Never a watched
  /// SELECT without the chatId predicate (REQ §10.2).
  Stream<List<MessageRow>> watchForChat(String chatId) {
    return (_forChat(chatId)).watch();
  }

  /// Same order, one-shot.
  Future<List<MessageRow>> getForChat(String chatId) {
    return (_forChat(chatId)).get();
  }

  /// The ids of [chatId]'s stored messages.
  Future<Set<String>> idsForChat(String chatId) async {
    final query = selectOnly(messages)
      ..addColumns([messages.id])
      ..where(messages.chatId.equals(chatId));
    return {for (final row in await query.get()) row.read(messages.id)!};
  }

  /// Total characters of stored message JSON for [chatId], 0 when it has no
  /// rows. Sizes a chat without decoding any message.
  Future<int> payloadLengthForChat(String chatId) async {
    final total = messages.payload.length.sum();
    final query = selectOnly(messages)
      ..addColumns([total])
      ..where(messages.chatId.equals(chatId));
    final row = await query.getSingle();
    return row.read(total) ?? 0;
  }

  /// Whether answer [messageId] is stored in [chatId] as finished.
  Future<bool> answerFinished(String chatId, String messageId) async {
    final row = await getMessage(chatId, messageId);
    return row != null && savedAnswerFinished(_decodePayloadMap(row.payload));
  }

  /// Whether an answer stored in [chatId] isn't marked as finished.
  Future<bool> hasUnfinishedAnswer(String chatId) async {
    final row = await customSelect(
      'SELECT EXISTS(SELECT 1 FROM messages WHERE chat_id = ? '
      "AND role = 'assistant' "
      r"AND json_extract(payload, '$.done') IS NOT 1) AS found",
      variables: [Variable.withString(chatId)],
      readsFrom: {messages},
    ).getSingle();
    return row.read<bool>('found');
  }

  Future<MessageRow?> getMessage(String chatId, String messageId) {
    return _messageById(chatId, messageId);
  }

  /// Root questions in history order. Avoid fetching a potentially large
  /// first attachment when the chat has no other root question.
  Future<List<MessageRow>> rootQuestionVersions(String chatId) async {
    // An OR across the two root spellings scans the entire chat on SQLite.
    // Drive the parent/role index from the two values instead.
    final rows = await customSelect(
      "WITH root(parent) AS (VALUES (NULL), ('')), ids AS ("
      'SELECT m.id FROM root CROSS JOIN messages m '
      'WHERE m.chat_id = ? AND m.parent_id IS root.parent '
      "AND m.role = 'user') "
      'SELECT * FROM messages WHERE chat_id = ? AND id IN (SELECT id FROM ids) '
      'AND EXISTS (SELECT 1 FROM ids LIMIT 1 OFFSET 1) '
      'ORDER BY order_index, id',
      variables: [Variable.withString(chatId), Variable.withString(chatId)],
      readsFrom: {messages},
    ).get();
    return [for (final row in rows) messages.map(row.data)];
  }

  /// Hangs what follows the messages [from], which go, on [to]: a question that
  /// waited for an answer that comes under another id. A pull would else take
  /// it for the first of the chat. The caller lists them under [to].
  Future<List<String>> moveReplies(
    String chatId, {
    required Set<String> from,
    required String to,
  }) async {
    final replies = await (select(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.parentId.isIn(from))).get();
    for (final reply in replies) {
      final payload = jsonDecode(reply.payload) as Map<String, dynamic>;
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(reply.id))).write(
        MessagesCompanion(
          parentId: Value(to),
          payload: Value(jsonEncode({...payload, 'parentId': to})),
        ),
      );
    }
    return [for (final reply in replies) reply.id];
  }

  /// The stored answers under question [questionId] of [chatId].
  Future<List<MessageRow>> getAnswersTo(String chatId, String questionId) {
    return (select(messages)..where(
          (t) =>
              t.chatId.equals(chatId) &
              t.parentId.equals(questionId) &
              t.role.equals('assistant'),
        ))
        .get();
  }

  /// Loads one page from the active branch, newest-first at the SQL boundary
  /// and chronological in the returned model. A cursor starts at its parent so
  /// adjacent pages never overlap.
  Future<MessageRowWindow> getActiveBranchPage(
    String chatId, {
    MessageWindowCursor? before,
    int limit = kChatTranscriptPageSize,
  }) async {
    final safeLimit = limit.clamp(1, 500).toInt();
    final primaryRows = await _activeBranchRows(
      chatId,
      before: before,
      limit: safeLimit + 1,
    );
    return _assembleWindow(chatId, primaryRows, safeLimit: safeLimit);
  }

  /// Watches a bounded latest window. Drift invalidates this query for changes
  /// to either the chat tip or any message row, then the same owner-scoped page
  /// query reconstructs versions.
  Stream<MessageRowWindow> watchActiveBranchWindow(
    String chatId, {
    int limit = kChatTranscriptPageSize,
  }) => lastingWatch(() => _watchActiveBranchWindow(chatId, limit: limit));

  Stream<MessageRowWindow> _watchActiveBranchWindow(
    String chatId, {
    required int limit,
  }) {
    final safeLimit = limit.clamp(1, 500).toInt();
    return customSelect(
      _activeBranchSql,
      variables: [
        Variable.withString(chatId),
        const Variable<String>(null),
        Variable.withString(chatId),
        Variable.withInt(safeLimit),
        Variable.withString(chatId),
        Variable.withInt(safeLimit + 1),
      ],
      readsFrom: {chats, messages},
    ).watch().asyncMap((rawRows) async {
      final primaryRows = rawRows
          .map((row) => messages.map(row.data))
          .toList(growable: false);
      return _assembleWindow(chatId, primaryRows, safeLimit: safeLimit);
    });
  }

  /// Explicit full-history boundary for completion, mutation, and export
  /// operations. The conversation parser follows the active tip and ignores
  /// abandoned branches while retaining them for sibling-version discovery.
  Future<List<MessageRow>> getCompleteActiveBranchRows(String chatId) async {
    final newestFirst = await _activeBranchRows(
      chatId,
      before: null,
      limit: kChatTranscriptMaxTraversalRows,
    );
    final primary = newestFirst.reversed.toList(growable: false);
    return (await _withVersionSiblings(
      chatId,
      primary,
      maxSiblingRows: null,
    )).rows;
  }

  Future<MessageRowWindow> _assembleWindow(
    String chatId,
    List<MessageRow> newestFirstRows, {
    required int safeLimit,
  }) async {
    final hasOlder = newestFirstRows.length > safeLimit;
    final selectedNewestFirst = hasOlder
        ? newestFirstRows.sublist(0, safeLimit)
        : newestFirstRows;
    final selected = selectedNewestFirst.reversed.toList(growable: false);
    final expanded = await _withVersionSiblings(
      chatId,
      selected,
      maxSiblingRows: _semanticSiblingRowCap,
    );
    return MessageRowWindow(
      primaryRows: List.unmodifiable(selected),
      rows: List.unmodifiable(expanded.rows),
      hasOlder: hasOlder,
      olderCursor: selected.isEmpty
          ? null
          : MessageWindowCursor(selected.first.id),
      semanticBoundaryTruncated: expanded.truncated,
    );
  }

  /// Marks an assistant placeholder as submitted/completed without changing its
  /// content. Headless completions use this after the server accepts the
  /// request so replay can distinguish "already sent, awaiting pull" from a
  /// resumable partial stream checkpoint.
  Future<bool> markAssistantResponseDone({
    required String chatId,
    required String messageId,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        final metadata = _asJsonMap(payload['metadata']);
        payload.remove('error');
        payload
          ..['isStreaming'] = false
          ..['done'] = true
          ..['metadata'] = <String, dynamic>{...metadata, 'responseDone': true};
      },
    );
  }

  /// Ends an assistant placeholder whose request a Stop kept from being sent:
  /// not streaming, done, its content as it is.
  ///
  /// [keepDirty] leaves the row's `dirty` as it is, for a row whose words may
  /// still be owed to the server: clearing it would let a pull's older copy
  /// win the merge over them.
  ///
  /// [unlessEnded]: the request went out, and the server may still write the
  /// answer. It says so with this error, which stays on this device, unless
  /// the answer is stored whole by now. With [saysWhy] off the answer has no error.
  Future<bool> markAssistantStopped({
    required String chatId,
    required String messageId,
    bool keepDirty = false,
    ChatMessageError? unlessEnded,
    bool saysWhy = true,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      keepDirty: keepDirty,
      mutate: (payload) {
        final metadata = _asJsonMap(payload['metadata']);
        if (unlessEnded != null &&
            payload['done'] == true &&
            metadata[kEndUnknownMetadataKey] != true &&
            _asJsonMap(payload['error'])['content'] != unlessEnded.content) {
          return;
        }
        payload
          ..['isStreaming'] = false
          ..['done'] = true;
        if (unlessEnded == null) return;
        if (saysWhy) payload['error'] = unlessEnded.toJson();
        payload['metadata'] = <String, dynamic>{
          ...metadata,
          kEndUnknownMetadataKey: true,
        };
      },
    );
  }

  /// Ends the answers [ids] of chat [chatId] as Stop does, and marks them to
  /// be saved: their requests never go out, so the server is not to end them.
  /// One that went out unheard may have its answer there, which the push then
  /// keeps ([kSettledHereMetadataKey]).
  Future<void> endAnswersUnsent(String chatId, Set<String> ids) =>
      transaction(() async {
        for (final id in ids) {
          await _updateAssistantPayload(
            chatId: chatId,
            messageId: id,
            mutate: (payload) => payload
              ..['isStreaming'] = false
              ..['done'] = true
              ..['metadata'] = <String, dynamic>{
                ..._asJsonMap(payload['metadata']),
                kSettledHereMetadataKey: true,
              },
          );
        }
        await (update(messages)
              ..where((t) => t.chatId.equals(chatId) & t.id.isIn(ids)))
            .write(const MessagesCompanion(dirty: Value(true)));
      });

  /// Durability barrier written immediately before the completion POST.
  ///
  /// The marker means submission may have started; it deliberately does not
  /// claim that the server accepted the request or that a response landed. A
  /// recreated outbox runner recovers by pull only, preventing a duplicate POST
  /// across crashes in the ambiguous marker-to-response window.
  Future<bool> markAssistantCompletionSubmitted({
    required String chatId,
    required String messageId,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        final metadata = _asJsonMap(payload['metadata'])
          ..remove('responseDone')
          ..remove(kEndUnknownMetadataKey)
          ..remove(kSettledHereMetadataKey);
        payload
          ..remove('error')
          ..remove('done')
          ..['isStreaming'] = true
          ..['metadata'] = <String, dynamic>{
            ...metadata,
            'completionSubmitted': true,
          };
      },
    );
  }

  /// Marks a placeholder whose question the server held instead of answering
  /// ([kCompletionHeldMetadataKey]), as part of the hold's record
  /// ([ChatsDao.recordHeldTurn]).
  Future<bool> markAssistantCompletionHeld({
    required String chatId,
    required String messageId,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        payload['metadata'] = <String, dynamic>{
          ..._asJsonMap(payload['metadata']),
          'completionSubmitted': true,
          kCompletionHeldMetadataKey: true,
        };
      },
    );
  }

  /// Settles a submitted placeholder with an explicit recovery error when the
  /// accepted request cannot be drained or found on the server. A later server
  /// pull may still replace this row with the authoritative response.
  Future<bool> markAssistantCompletionRecoveryFailed({
    required String chatId,
    required String messageId,
    required String error,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        final metadata = _asJsonMap(payload['metadata']);
        payload
          ..['isStreaming'] = false
          ..['done'] = true
          ..['error'] = <String, dynamic>{'content': error}
          ..['metadata'] = <String, dynamic>{
            ...metadata,
            'completionSubmitted': true,
            'responseDone': true,
          };
      },
    );
  }

  /// Settles a placeholder whose request was refused before it was sent, so it
  /// shows the reason and stops streaming like any failed turn.
  ///
  /// Unlike [markAssistantCompletionRecoveryFailed] this claims no submission:
  /// nothing reached the server, so a retry of the same operation may still
  /// send it. The refusal marker lets the outbox runner tell this row from a
  /// completed one.
  Future<bool> markAssistantCompletionRefused({
    required String chatId,
    required String messageId,
    required ChatMessageError? error,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        final metadata = _asJsonMap(payload['metadata']);
        if (error == null) {
          payload.remove('error');
        } else {
          payload['error'] = error.toJson();
        }
        payload
          ..['isStreaming'] = false
          ..['done'] = true
          ..['metadata'] = <String, dynamic>{
            ...metadata,
            'completionRefused': true,
          };
      },
    );
  }

  /// Records on an answer's row that its request went to a model one of the
  /// user's devices offers ([kCompletionViaTetherKey]), for an answer whose
  /// row a pull wrote after the request, and reads its stored error with it.
  Future<bool> recordAnswerViaTether({
    required String chatId,
    required String messageId,
  }) {
    return _updateAssistantPayload(
      chatId: chatId,
      messageId: messageId,
      mutate: (payload) {
        final recorded = payloadWithTetherRecord(payload);
        payload['metadata'] = recorded['metadata'];
        if (recorded['error'] != null) payload['error'] = recorded['error'];
      },
    );
  }

  Future<bool> _updateAssistantPayload({
    required String chatId,
    required String messageId,
    required void Function(Map<String, dynamic> payload) mutate,
    bool keepDirty = false,
  }) {
    return transaction(() async {
      final existing = await _messageById(chatId, messageId);
      if (existing == null) return false;

      final payload = _decodePayloadMap(existing.payload);
      payload
        ..putIfAbsent('id', () => messageId)
        ..putIfAbsent('role', () => existing.role)
        ..putIfAbsent('content', () => existing.content);
      mutate(payload);

      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId))).write(
        MessagesCompanion(
          payload: Value(
            jsonEncode(withGoneFieldsNamed(payload, existing.payload)),
          ),
          dirty: keepDirty || _wasWhole(existing, payload)
              ? const Value.absent()
              : const Value(false),
        ),
      );
      return true;
    });
  }

  /// Whether [existing] was finished before [payload] is stored in its place,
  /// and still is: its mark then is of a change made since, still to be saved.
  /// An answer being written has its placeholder's, which must not keep the
  /// server's answer out.
  bool _wasWhole(MessageRow? existing, Map<String, dynamic> payload) =>
      existing != null &&
      (existing.role == 'user' ||
          savedAnswerFinished(payload) &&
              savedAnswerFinished(_decodePayloadMap(existing.payload)));

  /// Local echo for D-07 (stream completion + pause checkpoint). One tx;
  /// caller holds the chat lock. No-op (returns false) when the chats row is
  /// absent. New rows get `orderIndex = max(order_index) + 1` for the chat;
  /// existing rows keep their orderIndex.
  ///
  /// Rows are written with `dirty = false`: in Phase 1 the server write still
  /// happens through the legacy API path, so no dirty rows may exist
  /// (RFC §7.4 line 2 — `upsertServerChat` fast-forward-replaces on that
  /// assumption). The outbox/dirty discipline arrives in Phase 2.
  ///
  /// With [keepDirty], an existing row keeps its `dirty` flag: an edit still
  /// to be pushed keeps it from a pull.
  Future<bool> upsertLocalEcho(MessageRowData row, {bool keepDirty = false}) {
    return transaction(() async {
      final chatExists = await (select(
        chats,
      )..where((t) => t.id.equals(row.chatId))).getSingleOrNull();
      if (chatExists == null) return false;

      await _upsertLocalEchoRow(row, keepDirty: keepDirty);
      return true;
    });
  }

  /// D-07 completed-turn echo. Caller holds the chat lock. Links the echoed
  /// user to the message it follows ([_parentOfEchoedTurn]) and the assistant
  /// to the echoed user, and advances chats.currentMessageId to the assistant,
  /// but for one the chat has gone on from ([_leadsTo]), in the same
  /// transaction as the message writes. What was marked as
  /// changed here and is still to be saved stays marked ([_wasWhole]).
  ///
  /// With [followsNothing] the user's is a first question, as one edited can be
  /// in a chat with more turns.
  Future<bool> upsertLocalEchoTurn({
    required String chatId,
    required MessageRowData? user,
    required MessageRowData assistant,
    bool followsNothing = false,
  }) {
    return transaction(() async {
      final chat = await (select(
        chats,
      )..where((t) => t.id.equals(chatId))).getSingleOrNull();
      if (chat == null) return false;

      final parent = await _parentOfEchoedTurn(
        user ?? assistant,
        currentTip: followsNothing ? null : chat.currentMessageId,
        turn: {?user?.id, assistant.id},
      );
      for (final row in [
        if (user != null) _withParent(user, parent),
        _withParent(assistant, user?.id ?? parent),
      ]) {
        final existing = await _messageById(chatId, row.id);
        await _upsertLocalEchoRow(
          row,
          keepDirty: _wasWhole(existing, row.payload),
        );
      }
      final tip = chat.currentMessageId;
      if (tip == null || !await _leadsTo(chatId, assistant.id, tip)) {
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(currentMessageId: Value(assistant.id)),
        );
      }
      attachedDatabase.chatsDao.noteLocalTurn(chatId);
      return true;
    });
  }

  /// Whether [messageId] is [tip] or stands before it in its branch. An answer is
  /// also stored again later, with its follow-ups or what a filter changed, and
  /// can end with the next question queued.
  Future<bool> _leadsTo(String chatId, String messageId, String tip) async {
    final row = await customSelect(
      'WITH RECURSIVE branch(id) AS (SELECT ? UNION '
      'SELECT message.parent_id FROM branch JOIN messages AS message '
      'ON message.chat_id = ? AND message.id = branch.id '
      'WHERE message.parent_id IS NOT NULL) '
      'SELECT EXISTS(SELECT 1 FROM branch WHERE id = ?) AS found',
      variables: [
        Variable.withString(tip),
        Variable.withString(chatId),
        Variable.withString(messageId),
      ],
      readsFrom: {messages},
    ).getSingle();
    return row.read<bool>('found');
  }

  /// Whether a question of chat [chatId] was put back here (`questionsPutBack`)
  /// while the server, by what is known of its copy, has it in a loop still.
  Future<bool> serverHasLoop(String chatId) async {
    final moved = await customSelect(
      'SELECT id, server_print FROM messages WHERE chat_id = ? '
      "AND role = 'user' AND instr(server_print || char(10), "
      "' ' || coalesce(parent_id, '') || char(10)) = 0",
      variables: [Variable.withString(chatId)],
    ).get();
    for (final row in moved) {
      final print = row.read<String>('server_print').split('\n').first;
      final parent = print.split(' ').last;
      if (await _leadsTo(chatId, row.read('id'), parent)) return true;
    }
    return false;
  }

  /// What [first], the first message of a turn, follows: a stored one what it
  /// did, a new one the message it names, where that is stored, else the last of
  /// the chat. A question answered again, or edited, is not at the end of the
  /// stored chat: hung there, it would follow its own later turns.
  Future<String?> _parentOfEchoedTurn(
    MessageRowData first, {
    required String? currentTip,
    required Set<String> turn,
  }) async {
    final stored = await _messageById(first.chatId, first.id);
    if (stored != null) {
      return turn.contains(stored.parentId) ? null : stored.parentId;
    }
    final named = first.parentId;
    if (named != null &&
        !turn.contains(named) &&
        await _messageById(first.chatId, named) != null) {
      return named;
    }
    return turn.contains(currentTip) ? null : currentTip;
  }

  Future<MessageRow?> _messageById(String chatId, String messageId) {
    return (select(messages)
          ..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId)))
        .getSingleOrNull();
  }

  // Bound recursion as well as the final result: ORDER BY otherwise walks the
  // entire history before LIMIT, including its growing cycle-detection path.
  static const String _activeBranchSql = '''
WITH RECURSIVE branch(id, parent_id, depth, path) AS (
  SELECT
    seed.id,
    seed.parent_id,
    0,
    ',' || seed.id || ','
  FROM messages AS seed
  JOIN chats AS owner ON owner.id = seed.chat_id
  WHERE owner.id = ?
    AND seed.id = COALESCE(
      (
        SELECT cursor_row.parent_id
        FROM messages AS cursor_row
        WHERE cursor_row.chat_id = owner.id
          AND cursor_row.id = ?
      ),
      (
        SELECT current_row.id
        FROM messages AS current_row
        WHERE current_row.chat_id = owner.id
          AND current_row.id = owner.current_message_id
      ),
      (
        SELECT fallback.id
        FROM messages AS fallback
        WHERE fallback.chat_id = owner.id
        ORDER BY
          fallback.created_at DESC,
          fallback.order_index DESC,
          fallback.id DESC
        LIMIT 1
      )
    )

  UNION ALL

  SELECT
    parent.id,
    parent.parent_id,
    branch.depth + 1,
    branch.path || parent.id || ','
  FROM branch
  JOIN messages AS parent
    ON parent.chat_id = ?
   AND parent.id = branch.parent_id
  WHERE branch.depth < ?
    AND instr(branch.path, ',' || parent.id || ',') = 0
)
SELECT message.*
FROM branch
JOIN messages AS message
  ON message.chat_id = ?
 AND message.id = branch.id
ORDER BY branch.depth ASC
LIMIT ?
''';

  Future<List<MessageRow>> _activeBranchRows(
    String chatId, {
    required MessageWindowCursor? before,
    required int limit,
  }) async {
    if (before != null) {
      final cursorRow = await _messageById(chatId, before.messageId);
      if (cursorRow?.parentId == null) return const [];
    }
    final rows = await customSelect(
      _activeBranchSql,
      variables: [
        Variable.withString(chatId),
        before == null
            ? const Variable<String>(null)
            : Variable.withString(before.messageId),
        Variable.withString(chatId),
        Variable.withInt(limit - 1),
        Variable.withString(chatId),
        Variable.withInt(limit),
      ],
      readsFrom: {chats, messages},
    ).get();
    return rows.map((row) => messages.map(row.data)).toList(growable: false);
  }

  Future<({List<MessageRow> rows, bool truncated})> _withVersionSiblings(
    String chatId,
    List<MessageRow> primaryRows, {
    required int? maxSiblingRows,
  }) async {
    if (primaryRows.isEmpty) {
      return (rows: const <MessageRow>[], truncated: false);
    }
    final siblingGroups = <(String?, String)>{
      for (final row in primaryRows) (row.parentId, row.role),
    }.toList(growable: false);
    final siblingRows = <QueryRow>[];
    var truncated = false;

    for (
      var offset = 0;
      offset < siblingGroups.length;
      offset += _siblingPredicateChunkSize
    ) {
      if (maxSiblingRows != null && siblingRows.length > maxSiblingRows) {
        truncated = true;
        break;
      }
      final chunk = siblingGroups.sublist(
        offset,
        (offset + _siblingPredicateChunkSize)
            .clamp(0, siblingGroups.length)
            .toInt(),
      );
      // Drive the existing parent/role index from the small group list; the
      // previous OR predicate let ORDER BY scan every message in the chat.
      final groups = List.filled(chunk.length, '(?, ?)').join(', ');
      final variables = <Variable>[
        for (final (parentId, role) in chunk) ...[
          Variable<String>(parentId),
          Variable.withString(role),
        ],
        Variable.withString(chatId),
      ];
      final remaining = maxSiblingRows == null
          ? null
          : maxSiblingRows + 1 - siblingRows.length;
      final siblingLimitClause = remaining == null ? '' : ' LIMIT $remaining';
      siblingRows.addAll(
        await customSelect(
          'WITH sibling_groups(parent_id, role) AS (VALUES $groups) '
          'SELECT message.* FROM sibling_groups AS sibling '
          'CROSS JOIN messages AS message '
          'WHERE message.chat_id = ? '
          'AND message.parent_id IS sibling.parent_id '
          'AND message.role = sibling.role '
          'ORDER BY message.created_at ASC, message.order_index ASC, message.id ASC'
          '$siblingLimitClause',
          variables: variables,
          readsFrom: {messages},
        ).get(),
      );
    }
    if (maxSiblingRows != null && siblingRows.length > maxSiblingRows) {
      truncated = true;
    }
    final retainedSiblingRows = truncated
        ? siblingRows.take(maxSiblingRows!)
        : siblingRows;
    final byId = <String, MessageRow>{
      for (final row in primaryRows) row.id: row,
      for (final row in retainedSiblingRows.map(
        (row) => messages.map(row.data),
      ))
        row.id: row,
    };
    final result = byId.values.toList()
      ..sort((left, right) {
        final byCreated = left.createdAt.compareTo(right.createdAt);
        if (byCreated != 0) return byCreated;
        final byOrder = left.orderIndex.compareTo(right.orderIndex);
        if (byOrder != 0) return byOrder;
        return left.id.compareTo(right.id);
      });
    return (rows: result, truncated: truncated);
  }

  Map<String, dynamic> _decodePayloadMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return _asJsonMap(decoded);
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  Map<String, dynamic> _asJsonMap(Object? value) {
    if (value is Map<String, dynamic>) return Map<String, dynamic>.from(value);
    if (value is Map) {
      return value.map((key, value) => MapEntry(key.toString(), value));
    }
    return <String, dynamic>{};
  }

  /// The messages of [rows], a server's copy of a chat. In a clone or fork
  /// each has the text of its documents from the chat it was made of, when
  /// that is here and the stored message has none of its own. A provider's
  /// reading of a PDF only if the message is not stored here yet: a stored one
  /// may have none on purpose.
  Future<List<MessageRowData>> withTextOfOrigin(ChatRows rows) async {
    final origin = rows.chat.rawExtra[kCloneOfKey];
    if (origin is! String || origin == rows.chat.id) return rows.messages;
    final known = {
      for (final row in await getForChat(origin)) row.id: row.payload,
    };
    if (known.isEmpty) return rows.messages;
    final stored = {
      for (final row in await getForChat(rows.chat.id)) row.id: row.payload,
    };
    return [
      for (final message in rows.messages)
        MessageRowData(
          id: message.id,
          chatId: message.chatId,
          parentId: message.parentId,
          role: message.role,
          content: message.content,
          model: message.model,
          createdAt: message.createdAt,
          orderIndex: message.orderIndex,
          payload: withStoredDeviceText(
            withStoredDeviceText(
              message.payload,
              stored[message.id],
              fromServer: true,
            ),
            known[message.id],
            fromServer: !stored.containsKey(message.id),
          ),
        ),
    ];
  }

  /// Keeps the text of the documents in [messages], by message id, for chat
  /// [chatId], which was sent to the server without it and is not stored here
  /// yet, or was pulled meanwhile. The chat's first pull puts it in place.
  Future<void> keepDeviceText(String chatId, List<MessageRowData> messages) =>
      transaction(() async {
        for (final message in messages) {
          if (identical(withoutDeviceText(message.payload), message.payload)) {
            continue;
          }
          final existing = await getMessage(chatId, message.id);
          if (existing == null) {
            await _upsertLocalEchoRow(message);
            continue;
          }
          await (update(
            this.messages,
          )..where((t) => t.chatId.equals(chatId) & t.id.equals(message.id)))
              .write(
                MessagesCompanion(
                  payload: Value(
                    jsonEncode(
                      withStoredDeviceText(
                        jsonDecode(existing.payload) as Map<String, dynamic>,
                        jsonEncode(message.payload),
                      ),
                    ),
                  ),
                ),
              );
        }
      });

  Future<void> _upsertLocalEchoRow(
    MessageRowData row, {
    bool keepDirty = false,
  }) async {
    final existing = await _messageById(row.chatId, row.id);

    final int orderIndex;
    if (existing != null) {
      orderIndex = existing.orderIndex;
    } else {
      final maxExpr = messages.orderIndex.max();
      final maxQuery = selectOnly(messages)
        ..addColumns([maxExpr])
        ..where(messages.chatId.equals(row.chatId));
      final maxRow = await maxQuery.getSingle();
      orderIndex = (maxRow.read(maxExpr) ?? -1) + 1;
    }

    await into(messages).insertOnConflictUpdate(
      MessagesCompanion.insert(
        id: row.id,
        chatId: row.chatId,
        parentId: Value(row.parentId),
        role: row.role,
        content: row.content,
        model: Value(row.model),
        createdAt: row.createdAt,
        orderIndex: orderIndex,
        payload: jsonEncode(
          withGoneFieldsNamed(
            withStoredContextSummary(
              withStoredRecord(
                withStoredOriginalText(
                  withStoredMessageMeta(row.payload, existing?.payload),
                  existing?.payload,
                ),
                existing?.payload,
              ),
              existing?.payload,
            ),
            existing?.payload,
          ),
        ),
        dirty: keepDirty ? const Value.absent() : const Value(false),
      ),
    );
  }

  MessageRowData _withParent(MessageRowData row, String? parentId) {
    return MessageRowData(
      id: row.id,
      chatId: row.chatId,
      parentId: parentId,
      role: row.role,
      content: row.content,
      model: row.model,
      createdAt: row.createdAt,
      orderIndex: row.orderIndex,
      payload: Map<String, dynamic>.from(row.payload)..['parentId'] = parentId,
    );
  }

  SimpleSelectStatement<$MessagesTable, MessageRow> _forChat(String chatId) {
    return select(messages)
      ..where((t) => t.chatId.equals(chatId))
      ..orderBy([
        (t) => OrderingTerm.asc(t.createdAt),
        (t) => OrderingTerm.asc(t.orderIndex),
      ]);
  }
}
