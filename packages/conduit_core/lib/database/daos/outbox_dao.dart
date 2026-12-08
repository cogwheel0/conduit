import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../sync/id_remapper.dart' show createChatContentHash;
import '../app_database.dart';
import '../mappers/conversation_assembler.dart';
import '../mappers/note_mapper.dart';
import '../tables/outbox.dart';

part 'outbox_dao.g.dart';

/// Outbox op kinds (CDT-RFC-001 §7.2, A1). Persisted as the enum NAME string
/// in `OutboxOps.kind`.
enum OutboxKind {
  createChat,
  updateChat,
  deleteChat,
  requestCompletion,
  folderUpsert,
  folderDelete,
  // ---- Phase 5 notes (CDT-RFC-001 D-11) ----
  noteCreate,
  noteUpdate,
  noteDelete,
  notePin,

  /// Messages to delete from the server's copy of a chat, one by one
  /// ([kDeleteMessagesIdsKey]): the empty answers of a question Open WebUI
  /// holds behind a running reply, which the server answers only once
  /// nothing answers it. Never coalesced; a message already gone is done.
  deleteMessages;

  /// Parses a persisted kind name; null for an unknown/legacy string so the
  /// drainer can skip it without crashing (A1).
  static OutboxKind? fromName(String name) {
    for (final kind in OutboxKind.values) {
      if (kind.name == name) return kind;
    }
    return null;
  }

  /// Folder ops live in their own coalescing/lock domain (A1, A3).
  bool get isFolderKind =>
      this == OutboxKind.folderUpsert || this == OutboxKind.folderDelete;

  /// Note ops live in their own lock domain (Phase 5) for adapter ownership
  /// routing — parallels [isFolderKind].
  bool get isNoteKind =>
      this == OutboxKind.noteCreate ||
      this == OutboxKind.noteUpdate ||
      this == OutboxKind.noteDelete ||
      this == OutboxKind.notePin;
}

/// Typed payload for a `requestCompletion` outbox op (W1/W3/W4).
///
/// Serializes to exactly the map shape the drainer/[RequestCompletionRunner]
/// expects (`assistantMessageId`, `model`, `toolIds`, and the optional
/// streaming-session knobs). The completion never snapshots the request
/// messages — only the routing/model knobs that cannot be re-derived from rows
/// live here; the runner rebuilds the message list from DB rows at drain time
/// (§3.iii).
class RequestCompletionPayload {
  const RequestCompletionPayload({
    required this.assistantMessageId,
    required this.model,
    this.toolIds = const <String>[],
    this.filterIds = const <String>[],
    this.terminalId,
    this.enableWebSearch = false,
    this.enableImageGeneration = false,
    this.enableCodeInterpreter = false,
    this.isVoiceMode = false,
    this.sessionIdOverride,
    this.chatSettings,
    this.comparison,
    this.stopped = false,
    this.submitted = false,
    this.held = false,
    this.heldQuestionId,
    this.heldEarlierIds = const <String>[],
    this.queue = false,
  });

  /// The placeholder assistant message id — the SAME id used for the in-memory
  /// optimistic bubble AND the DB placeholder row (R8 anti-desync invariant).
  final String assistantMessageId;

  /// Model id resolved at enqueue time (or `''` to let the runner fall back to
  /// the default-model provider at drain time, per the task-queue migration).
  final String model;
  final List<String> toolIds;
  final List<String> filterIds;
  final String? terminalId;
  final bool enableWebSearch;
  final bool enableImageGeneration;

  /// Whether the turn was admitted with the code interpreter. False for an op
  /// queued before this field existed, which never ran it. Replay rechecks that
  /// the server still allows it rather than reading the composer.
  final bool enableCodeInterpreter;
  final bool isVoiceMode;
  final String? sessionIdOverride;

  /// The chat-level generation settings the turn was admitted with. Null for
  /// an op queued before this field existed: replay then reads the chat's
  /// stored params at drain time, as it always did. A non-null snapshot with
  /// empty params is a deliberate "no overrides" and is replayed as such even
  /// if the chat gains params afterwards.
  final OpenWebUiChatSettingsSnapshot? chatSettings;

  /// The answers a multi-model turn was admitted with. Null for an ordinary
  /// single-answer turn and for every op queued before comparisons existed; a
  /// non-null value is a group that replays as ONE request. [assistantMessageId]
  /// and [model] stay the first slot's, so a reader that does not know about
  /// groups still finds the primary answer.
  final ComparisonGroupSnapshot? comparison;

  /// A Stop reached this turn before its request went out (at admission, or
  /// while an attempt prepared it): it never sends, on any attempt, retry or
  /// later run of the app, and its answer is settled as stopped instead.
  final bool stopped;

  /// The server took the request ([ChatsDao.recordCompletionSubmitted]).
  /// Every later attempt only collects the answers, by pull, and never sends
  /// the request again. Kept here, beside the op, because a pull rewrites the
  /// answers' rows and the mark on them with it. An op queued before this
  /// field existed has only that mark.
  final bool submitted;

  /// The request went out and the server held its question [heldQuestionId]
  /// behind a reply still running ([ChatsDao.recordHeldTurn]). Every later
  /// attempt only settles the turn, its empty answers' delete included, and
  /// never sends it again. Kept here, beside the op, because a pull rewrites
  /// the answers' rows.
  final bool held;
  final String? heldQuestionId;

  /// The empty answers an earlier hold of [heldQuestionId] left, which this
  /// turn's settle takes for no answer either.
  final List<String> heldEarlierIds;

  /// The turn asks Open WebUI 0.13.5 to hold its question under a reply
  /// still running (`queue`), set when it was admitted. The server first
  /// moves the question to the newest message below its parent, which must
  /// be the question itself: until the request goes, no push of the chat
  /// carries the answer ([OutboxDao.answersKeptForQueue]). A chat's ops run
  /// in order, so none runs between this op's first attempt and its end.
  /// Taken as that attempt sends ([OutboxDao.takeQueueAsk]): a later one,
  /// which may find the answer the first one stored, never asks.
  final bool queue;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'assistantMessageId': assistantMessageId,
    'model': model,
    'toolIds': toolIds,
    'filterIds': filterIds,
    if (terminalId != null) 'terminalId': terminalId,
    'enableWebSearch': enableWebSearch,
    'enableImageGeneration': enableImageGeneration,
    if (enableCodeInterpreter) 'enableCodeInterpreter': true,
    'isVoiceMode': isVoiceMode,
    if (sessionIdOverride != null) 'sessionIdOverride': sessionIdOverride,
    if (chatSettings != null) 'chatSettings': chatSettings!.toJson(),
    if (comparison != null) 'comparison': comparison!.toJson(),
    if (stopped) 'stopped': true,
    if (submitted) 'submitted': true,
    if (held) 'held': true,
    if (heldQuestionId != null) 'heldQuestionId': heldQuestionId,
    if (heldEarlierIds.isNotEmpty) 'heldEarlierIds': heldEarlierIds,
    if (queue) 'queue': true,
  };

  static RequestCompletionPayload fromJson(Map<String, dynamic> json) {
    return RequestCompletionPayload(
      assistantMessageId: json['assistantMessageId'] as String,
      model: json['model'] is String ? json['model'] as String : '',
      toolIds: _stringList(json['toolIds']),
      filterIds: _stringList(json['filterIds']),
      terminalId: json['terminalId'] is String
          ? json['terminalId'] as String
          : null,
      enableWebSearch: json['enableWebSearch'] == true,
      enableImageGeneration: json['enableImageGeneration'] == true,
      enableCodeInterpreter: json['enableCodeInterpreter'] == true,
      isVoiceMode: json['isVoiceMode'] == true,
      sessionIdOverride: json['sessionIdOverride'] is String
          ? json['sessionIdOverride'] as String
          : null,
      chatSettings: OpenWebUiChatSettingsSnapshot.tryFromJson(
        json['chatSettings'],
      ),
      // Only an absent key is a single-answer turn; a present value of any
      // shape is a group, and a damaged one is refused at replay.
      comparison: json.containsKey('comparison')
          ? ComparisonGroupSnapshot.fromJson(json['comparison'])
          : null,
      stopped: json['stopped'] == true,
      submitted: json['submitted'] == true,
      held: json['held'] == true,
      heldQuestionId: json['heldQuestionId'] is String
          ? json['heldQuestionId'] as String
          : null,
      heldEarlierIds: _stringList(json['heldEarlierIds']),
      queue: json['queue'] == true,
    );
  }

  static List<String> _stringList(Object? value) {
    if (value is List) {
      return [
        for (final e in value)
          if (e is String) e,
      ];
    }
    return const <String>[];
  }
}

/// Outbox op statuses (A2).
/// Payload key of an `updateChat` op that records a local edit of the chat's
/// own generation `params` (see [OutboxDao.hasPendingParamsEdit]).
const String kUpdateChatParamsEditKey = 'paramsEdit';

/// Payload key of an `updateChat` op that records an explicit local choice of
/// the chat's active branch (see [OutboxDao.hasPendingBranchEdit]).
const String kUpdateChatBranchEditKey = 'branchEdit';

/// Every flag an `updateChat` payload may carry.
const Set<String> kUpdateChatEditFlagKeys = <String>{
  kUpdateChatParamsEditKey,
  kUpdateChatBranchEditKey,
};

/// Payload key of a `deleteMessages` op: the ids of the messages to delete.
const String kDeleteMessagesIdsKey = 'messageIds';

/// Payload key of a `folderUpsert` op that opens or closes the folder in the
/// sidebar (see [OutboxDao.folderIdsWithUnsentExpandedEdit]).
const String kFolderExpandedKey = 'isExpanded';

class OutboxStatus {
  OutboxStatus._();

  static const String pending = 'pending';
  static const String inFlight = 'inFlight';
  static const String failed = 'failed';
}

/// Transactional op queue accessor (CDT-RFC-001 §7.2, §7.3, §10).
///
/// Enqueue methods carry NO internal `transaction(() ...)` — they are plain
/// INSERT/coalesce statements meant to run INSIDE the caller's already-open
/// transaction (the extended `ChatsDao`/`FoldersDao` mutation methods), so an
/// op can never exist without its rows (REQ §7.2.1). Drift nesting makes the
/// `transaction()`-wrapped claim/mark helpers safe to call standalone too.
@DriftAccessor(tables: [OutboxOps])
class OutboxDao extends DatabaseAccessor<AppDatabase> with _$OutboxDaoMixin {
  OutboxDao(super.db);

  /// Bounds each claim query so a large offline outbox is scanned in chunks
  /// rather than materialized into one Dart list.
  static const int _claimCandidateBatchSize = 128;

  /// Coalesces against existing PENDING ops for [chatId] per A3, then inserts
  /// a fresh `pending` op (attempts=0, nextAttemptAt=null) UNLESS coalescing
  /// determined the new op is a no-op. Returns the surviving seq: the new
  /// row's seq when inserted, or the seq of the pending op that already
  /// covers this effect (the newest such op) when collapsed, or `-1` when the
  /// op annihilated itself with no survivor (e.g. deleteChat over a pending
  /// createChat).
  ///
  /// MUST be invoked inside an open transaction; the coalescing read + delete
  /// + insert must be atomic with the caller's row writes.
  Future<int> enqueue({
    required OutboxKind kind,
    String? chatId,
    Map<String, dynamic> payload = const {},
    String? contentHash,
  }) async {
    _validatePayload(kind, payload, contentHash);

    final decision = await _coalesce(
      kind: kind,
      chatId: chatId,
      payload: payload,
    );

    if (decision.deletions.isNotEmpty) {
      await (delete(outboxOps)..where(
            (t) =>
                t.seq.isIn(decision.deletions) &
                t.status.equals(OutboxStatus.pending),
          ))
          .go();
    }

    // Payload merge into a surviving op: when consecutive patch-like ops
    // collapse, the survivor's payload is the UNION of the earlier patch and the
    // new one (new keys win, with per-kind exceptions such as local folder
    // create). Done before the early return so a collapse still persists the
    // merged map.
    if ((decision.mergedPayload != null ||
            decision.mergedContentHash != null) &&
        decision.survivorSeq != null) {
      await (update(
        outboxOps,
      )..where((t) => t.seq.equals(decision.survivorSeq!))).write(
        OutboxOpsCompanion(
          payload: decision.mergedPayload == null
              ? const Value.absent()
              : Value(jsonEncode(decision.mergedPayload)),
          contentHash: decision.mergedContentHash == null
              ? const Value.absent()
              : Value(decision.mergedContentHash),
        ),
      );
    }

    if (!decision.insert) {
      return decision.survivorSeq ?? -1;
    }

    final seq = await into(outboxOps).insert(
      OutboxOpsCompanion.insert(
        kind: kind.name,
        chatId: Value(chatId),
        payload: Value(jsonEncode(payload)),
        status: const Value(OutboxStatus.pending),
        attempts: const Value(0),
        nextAttemptAt: const Value(null),
        contentHash: Value(contentHash),
      ),
    );
    return seq;
  }

  /// Atomically claims the lowest-seq runnable op (A2). Runnable means:
  /// `status='pending'`, due (`nextAttemptAt IS NULL OR <= now`), its queue
  /// domain is not [busyChatIds], AND it is the per-domain head (no smaller-seq
  /// op for the same domain+id is still live — strict FIFO for chat, folder, and
  /// note domains). On hit, flips the row to `inFlight` and returns it; null
  /// when nothing is runnable.
  ///
  /// chatId-NULL ops form a single independent stream keyed on the SQL NULL
  /// group; [busyChatIds] may contain the sentinel `'<null>'` to mark that
  /// stream busy.
  Future<OutboxOp?> claimNextRunnable({
    required int nowEpochSeconds,
    required Set<String> busyChatIds,
  }) {
    return transaction(() async {
      var offset = 0;
      while (true) {
        final candidates =
            await (select(outboxOps)
                  ..where(
                    (t) =>
                        t.status.equals(OutboxStatus.pending) &
                        (t.nextAttemptAt.isNull() |
                            t.nextAttemptAt.isSmallerOrEqualValue(
                              nowEpochSeconds,
                            )),
                  )
                  ..orderBy([(t) => OrderingTerm.asc(t.seq)])
                  ..limit(_claimCandidateBatchSize, offset: offset))
                .get();

        if (candidates.isEmpty) return null;

        for (final op in candidates) {
          final busyKey = busyKeyFor(op);
          if (busyChatIds.contains(busyKey)) {
            continue;
          }

          if (!await _isChatHead(op)) continue;

          await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
            const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
          );
          return op.copyWith(status: OutboxStatus.inFlight);
        }

        if (candidates.length < _claimCandidateBatchSize) return null;
        offset += _claimCandidateBatchSize;
      }
    });
  }

  /// True when no still-live (pending|inFlight) OR parked (failed) op with a
  /// smaller seq shares [op]'s chat. A parked predecessor is NOT success, so it
  /// must block a dependent op (e.g. a requestCompletion behind a parked
  /// createChat) from running — §7.2 "requestCompletion executes only after the
  /// chat's preceding ops succeeded". The manual-retry affordance
  /// ([requeueParked]) re-arms the parked head, which then unblocks its
  /// dependents on the next claim. A parked op that nothing depends on
  /// ([parkedOpHoldsUpLaterOps]) blocks nothing.
  Future<bool> _isChatHead(OutboxOp op) async {
    final live = [OutboxStatus.pending, OutboxStatus.inFlight];
    final predecessor =
        await (select(outboxOps)
              ..where(
                (t) =>
                    t.kind.isIn(_domainKindNamesForName(op.kind)) &
                    (op.chatId == null
                        ? t.chatId.isNull()
                        : t.chatId.equals(op.chatId!)) &
                    t.seq.isSmallerThanValue(op.seq) &
                    (_failedPredecessorsBlock(op)
                        ? t.status.isIn(live) |
                              (t.status.equals(OutboxStatus.failed) &
                                  t.kind
                                      .equals(OutboxKind.deleteMessages.name)
                                      .not())
                        : t.status.isIn(live)),
              )
              ..limit(1))
            .getSingleOrNull();
    return predecessor == null;
  }

  /// Whether a parked op of [kind] holds up the later ops of its chat. A
  /// held answer's delete does not: a pull and a push leave that answer out
  /// while its delete waits, parked or not, and nothing after it needs it
  /// gone from the server. It is sent again once the session is found to
  /// still own the chat (`PushSync.rearmOwnedMessageDeletes`).
  static bool parkedOpHoldsUpLaterOps(String kind) =>
      kind != OutboxKind.deleteMessages.name;

  /// The parked ops of [kind], oldest first.
  Future<List<OutboxOp>> parkedOfKind(OutboxKind kind) =>
      (select(outboxOps)
            ..where(
              (t) =>
                  t.kind.equals(kind.name) &
                  t.status.equals(OutboxStatus.failed),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
          .get();

  bool _failedPredecessorsBlock(OutboxOp op) {
    return switch (OutboxKind.fromName(op.kind)) {
      OutboxKind.deleteChat ||
      OutboxKind.deleteMessages ||
      OutboxKind.folderDelete ||
      OutboxKind.noteDelete => false,
      _ => true,
    };
  }

  /// The op [seq] as it is stored now, or null once it is gone.
  Future<OutboxOp?> opBySeq(int seq) =>
      (select(outboxOps)..where((t) => t.seq.equals(seq))).getSingleOrNull();

  /// [opBySeq], as it changes.
  Stream<OutboxOp?> watchOpBySeq(int seq) =>
      (select(outboxOps)..where((t) => t.seq.equals(seq))).watchSingleOrNull();

  /// The `createChat` op of chat [chatId] still to be sent or under way, or
  /// null when there is none.
  Future<OutboxOp?> liveCreateForChat(String chatId) =>
      (select(outboxOps)
            ..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.createChat.name) &
                  t.status.isIn(const [
                    OutboxStatus.pending,
                    OutboxStatus.inFlight,
                  ]),
            )
            ..limit(1))
          .getSingleOrNull();

  /// Whether a Stop marked the `requestCompletion` op of
  /// [assistantMessageId] in [chatId] ([RequestCompletionPayload.stopped]).
  Future<bool> completionStopped(
    String chatId,
    String assistantMessageId,
  ) async {
    final ops =
        await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get();
    return ops.any((op) {
      final Object? payload;
      try {
        payload = jsonDecode(op.payload);
      } on FormatException {
        return false;
      }
      return payload is Map &&
          payload['assistantMessageId'] == assistantMessageId &&
          payload['stopped'] == true;
    });
  }

  /// Removes a completed op (A2 — no terminal history, mirrors the lean
  /// legacy queue). Success implicitly resets backoff (the row is gone).
  Future<void> markDone(int seq) {
    return (delete(outboxOps)..where((t) => t.seq.equals(seq))).go();
  }

  /// Stays `pending` (so the next claim re-picks it after backoff) with a
  /// bumped attempt count and a fresh [nextAttemptAt] (A2).
  Future<void> markFailedRetryable(
    int seq, {
    required String error,
    required int nextAttemptAt,
  }) {
    return customUpdate(
      'UPDATE outbox_ops SET status = ?, attempts = attempts + 1, '
      'last_error = ?, next_attempt_at = ? WHERE seq = ?',
      variables: [
        Variable.withString(OutboxStatus.pending),
        Variable.withString(error),
        Variable.withInt(nextAttemptAt),
        Variable.withInt(seq),
      ],
      updates: {outboxOps},
      updateKind: UpdateKind.update,
    );
  }

  /// Reschedules an op that should remain pending without burning retry
  /// attempts. Used for non-attempt deferrals such as offline checks or a live
  /// stream already owning a queued completion.
  Future<void> markDeferred(
    int seq, {
    required String error,
    required int nextAttemptAt,
  }) {
    return customUpdate(
      'UPDATE outbox_ops SET status = ?, last_error = ?, '
      'next_attempt_at = ? WHERE seq = ?',
      variables: [
        Variable.withString(OutboxStatus.pending),
        Variable.withString(error),
        Variable.withInt(nextAttemptAt),
        Variable.withInt(seq),
      ],
      updates: {outboxOps},
      updateKind: UpdateKind.update,
    );
  }

  /// Reschedules an op that could not be tried only because the device was
  /// offline (§7.2). Stays `pending` and pushes [nextAttemptAt] forward to pace
  /// re-checks, but does NOT bump `attempts`: an offline no-op is not a real
  /// send attempt, so it must not consume the requestCompletion N=5 budget
  /// (otherwise a long offline stretch parks a perfectly good completion the
  /// instant connectivity returns). `lastError` is recorded for diagnostics.
  Future<void> markOfflineDeferred(int seq, {required int nextAttemptAt}) {
    return markDeferred(seq, error: 'offline', nextAttemptAt: nextAttemptAt);
  }

  /// Terminal `failed` until a manual retry (requestCompletion N=5 §7.2).
  Future<void> markParked(int seq, {required String error}) {
    return customUpdate(
      'UPDATE outbox_ops SET status = ?, attempts = attempts + 1, '
      'last_error = ?, next_attempt_at = NULL WHERE seq = ?',
      variables: [
        Variable.withString(OutboxStatus.failed),
        Variable.withString(error),
        Variable.withInt(seq),
      ],
      updates: {outboxOps},
      updateKind: UpdateKind.update,
    );
  }

  /// Crash recovery (§7.2/§11): an op flipped to `inFlight` by [claimNextRunnable]
  /// is only marked done AFTER its network push fully returns. If the process is
  /// killed mid-push the op is left stranded as `inFlight`: it never re-runs AND
  /// (because [_isChatHead] treats inFlight as a live predecessor) it
  /// permanently blocks every later op for the same chat. This resets every
  /// stranded `inFlight` row back to `pending` so it is re-claimable, leaving
  /// `attempts`/`nextAttemptAt` intact so backoff/N=5 budgets still apply across
  /// process death. MUST run once at drainer/engine startup BEFORE the first
  /// drain. Returns the number of ops reclaimed.
  Future<int> resetInFlightToPending() {
    return (update(outboxOps)
          ..where((t) => t.status.equals(OutboxStatus.inFlight)))
        .write(const OutboxOpsCompanion(status: Value(OutboxStatus.pending)));
  }

  /// Looks up a PENDING create op carrying [contentHash] (§7.3 crash heal).
  /// Used by pull-merge paths to detect that a server object was already minted
  /// for a local create that crashed before committing its remap, so the remap
  /// can be completed instead of inserting/POSTing a duplicate.
  ///
  /// `inFlight` is deliberately EXCLUDED: an inFlight op is owned by a live
  /// drain worker (mid-push/mid-remap), so the heal must not race it. Stranded
  /// inFlight ops are first reset to `pending` by [resetInFlightToPending] at
  /// startup, after which they become eligible here. `failed`/parked rows are
  /// also excluded (a parked create is not awaiting heal).
  Future<OutboxOp?> pendingCreateForHash(
    String contentHash, {
    OutboxKind kind = OutboxKind.createChat,
  }) {
    return (select(outboxOps)
          ..where(
            (t) =>
                t.kind.equals(kind.name) &
                t.contentHash.equals(contentHash) &
                t.status.equals(OutboxStatus.pending),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// Atomically reserves the pending create op carrying [contentHash] for
  /// crash-heal. The row is flipped to `inFlight` before pull-side remap takes
  /// any local-id lock, so a drain worker cannot claim the same create and form
  /// an opposite-order lock cycle.
  Future<OutboxOp?> claimPendingCreateForHash(
    String contentHash, {
    OutboxKind kind = OutboxKind.createChat,
  }) {
    return transaction(() async {
      final op =
          await (select(outboxOps)
                ..where(
                  (t) =>
                      t.kind.equals(kind.name) &
                      t.contentHash.equals(contentHash) &
                      t.status.equals(OutboxStatus.pending),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.seq)])
                ..limit(1))
              .getSingleOrNull();
      if (op == null) return null;

      final updated =
          await (update(outboxOps)..where(
                (t) =>
                    t.seq.equals(op.seq) &
                    t.status.equals(OutboxStatus.pending),
              ))
              .write(
                const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
              );
      if (updated == 0) return null;
      return op.copyWith(status: OutboxStatus.inFlight);
    });
  }

  /// Cheap preflight for the §7.3 crash-heal path. Lets pull skip expensive
  /// content-hash computation when no pending create of [kind] could match.
  Future<bool> hasPendingCreateContentHashes({
    OutboxKind kind = OutboxKind.createChat,
  }) async {
    final row =
        await (select(outboxOps)
              ..where(
                (t) =>
                    t.kind.equals(kind.name) &
                    t.contentHash.isNotNull() &
                    t.status.equals(OutboxStatus.pending),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  /// Manual-retry affordance (A2): re-arms a parked op for an immediate
  /// attempt. attempts is reset to 0 so the user gets a fresh N=5 budget;
  /// lastError is cleared.
  Future<void> requeueParked(int seq, {required int nowEpochSeconds}) {
    return (update(outboxOps)..where(
          (t) => t.seq.equals(seq) & t.status.equals(OutboxStatus.failed),
        ))
        .write(
          OutboxOpsCompanion(
            status: const Value(OutboxStatus.pending),
            attempts: const Value(0),
            nextAttemptAt: Value(nowEpochSeconds),
            lastError: const Value(null),
          ),
        );
  }

  /// Manual retry for an already-pending op whose backoff/offline marker is
  /// keeping it from being claimed immediately.
  Future<void> retryPendingNow(int seq, {required int nowEpochSeconds}) {
    return (update(outboxOps)..where(
          (t) => t.seq.equals(seq) & t.status.equals(OutboxStatus.pending),
        ))
        .write(
          OutboxOpsCompanion(
            nextAttemptAt: Value(nowEpochSeconds),
            lastError: const Value(null),
          ),
        );
  }

  /// Manual "retry without reasoning effort" (issue #779 recovery): freezes
  /// an explicit `automatic` into the queued `requestCompletion`'s settings
  /// snapshot so the replay goes out without the parameter the provider
  /// rejected. Freezing rather than deleting is deliberate: a replay that
  /// finds no saved value falls back to the admitted global defaults, which
  /// a model that advertises support still receives — while an explicit
  /// automatic is dropped at the request boundary whatever the model or the
  /// globals say. Returns false when [seq] is not a completion op. With no
  /// readable snapshot the replay would read the chat's live params, so the
  /// frozen copy is seeded from those.
  Future<bool> freezeAutomaticReasoningEffortOnCompletion(int seq) async {
    final op =
        await (select(outboxOps)..where((t) => t.seq.equals(seq)))
            .getSingleOrNull();
    if (op == null || op.kind != OutboxKind.requestCompletion.name) {
      return false;
    }
    final payload = _decodePayload(op.payload);
    final existing = OpenWebUiChatSettingsSnapshot.tryFromJson(
      payload['chatSettings'],
    );
    final liveParams = existing != null || op.chatId == null || op.chatId!.isEmpty
        ? null
        : await attachedDatabase.chatsDao.getChatParams(op.chatId!);
    final frozen = OpenWebUiChatSettingsSnapshot(
      params: <String, dynamic>{
        ...?existing?.params,
        ...?liveParams,
        'reasoning_effort': 'automatic',
      },
      // The picker's admitted value goes too; the explicit automatic above
      // already outranks it at the request boundary.
      reasoningEffort: null,
      baseline: existing?.baseline,
    );
    payload['chatSettings'] = frozen.toJson();
    await (update(outboxOps)..where((t) => t.seq.equals(seq))).write(
      OutboxOpsCompanion(payload: Value(jsonEncode(payload))),
    );
    return true;
  }

  /// Connectivity-regained backoff reset (A6/A7): re-arms every pending op for
  /// an immediate attempt. attempts/lastError are left intact.
  Future<void> resetBackoffForPending({required int nowEpochSeconds}) {
    return (update(outboxOps)
          ..where((t) => t.status.equals(OutboxStatus.pending)))
        .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));
  }

  /// Rewrites the chat id on live and parked ops during ID remap (§7.3, §B).
  /// Called ONLY inside the IdRemapper transaction; never standalone.
  Future<void> rewriteChatId({
    required String fromChatId,
    required String toChatId,
  }) {
    return (update(outboxOps)..where(
          (t) =>
              t.chatId.equals(fromChatId) &
              t.status.isIn(const [
                OutboxStatus.pending,
                OutboxStatus.inFlight,
                OutboxStatus.failed,
              ]),
        ))
        .write(OutboxOpsCompanion(chatId: Value(toChatId)));
  }

  /// Whether some op waits to be sent: one pending or under way that heads
  /// its queue ([_isChatHead]), as the drainer would claim it. The ops behind
  /// it follow it; with no such op, every live one is held up for good behind
  /// a parked op, which only a manual retry moves.
  Stream<bool> watchWaitingToBeSent() {
    return (select(outboxOps)
          ..where(
            (t) => t.status.isIn(const [
              OutboxStatus.pending,
              OutboxStatus.inFlight,
            ]),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .watch()
        .asyncMap((live) async {
          // Only the first live op of a queue can head it.
          final queues = <(String, String?)>{};
          for (final op in live) {
            final queue = (_domainKindNamesForName(op.kind).first, op.chatId);
            if (!queues.add(queue)) continue;
            if (await _isChatHead(op)) return true;
          }
          return false;
        })
        .distinct();
  }

  /// Live count of not-yet-terminal ops (pending|inFlight) — drives the
  /// "drain on increase" trigger (A7).
  Stream<int> watchPendingCount() {
    final countExpr = outboxOps.seq.count();
    final query = selectOnly(outboxOps)
      ..addColumns([countExpr])
      ..where(
        outboxOps.status.isIn(const [
          OutboxStatus.pending,
          OutboxStatus.inFlight,
        ]),
      );
    return query.watchSingle().map((row) => row.read(countExpr) ?? 0);
  }

  /// Parked ops for [chatId] — drives the parked-failure UI affordance (A7,
  /// Wiring D).
  Stream<List<OutboxOp>> watchParkedForChat(String chatId) {
    return (select(outboxOps)
          ..where(
            (t) =>
                t.chatId.equals(chatId) & t.status.equals(OutboxStatus.failed),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .watch();
  }

  /// Queued request-completion ops for [chatId] (pending|failed, seq ASC).
  /// This is intentionally narrower than [watchPendingCount]: the chat UI only
  /// needs user-actionable assistant placeholders, not unrelated sync work.
  Stream<List<OutboxOp>> watchQueuedCompletionsForChat(String chatId) {
    return (select(outboxOps)
          ..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.kind.equals(OutboxKind.requestCompletion.name) &
                t.status.isIn(const [
                  OutboxStatus.pending,
                  OutboxStatus.failed,
                ]),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .watch();
  }

  /// The live ops (pending, in flight or parked; seq ASC) of every chat
  /// that has a queued request-completion, or of [chatId] alone. A chat's
  /// ops run in order, so what holds an answer's request up can be an
  /// earlier op of its chat, its create or update: the queued-completion
  /// display (`queuedCompletionDisplaysOf`) reads them together.
  Stream<List<OutboxOp>> watchChatQueuesWithCompletions({String? chatId}) {
    final withCompletion = selectOnly(outboxOps)
      ..addColumns([outboxOps.chatId])
      ..where(
        outboxOps.kind.equals(OutboxKind.requestCompletion.name) &
            outboxOps.status.isIn(const [
              OutboxStatus.pending,
              OutboxStatus.failed,
            ]),
      );
    return (select(outboxOps)
          ..where(
            (t) =>
                t.status.isIn(const [
                  OutboxStatus.pending,
                  OutboxStatus.inFlight,
                  OutboxStatus.failed,
                ]) &
                t.chatId.isInQuery(withCompletion) &
                (chatId == null
                    ? const Constant<bool>(true)
                    : t.chatId.equals(chatId)),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .watch();
  }

  /// Queued request-completion ops in every chat (pending|failed, seq ASC):
  /// what a host that shows several chats at once watches to know which
  /// chats' queued answers changed.
  Stream<List<OutboxOp>> watchQueuedCompletions() {
    return (select(outboxOps)
          ..where(
            (t) =>
                t.kind.equals(OutboxKind.requestCompletion.name) &
                t.status.isIn(const [
                  OutboxStatus.pending,
                  OutboxStatus.failed,
                ]),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .watch();
  }

  /// All pending ops for [chatId] (seq ASC) — coalescing + tests (A2).
  Future<List<OutboxOp>> pendingForChat(
    String chatId, {
    OutboxKind? domainKind,
  }) {
    final query = select(outboxOps)
      ..where(
        (t) => t.chatId.equals(chatId) & t.status.equals(OutboxStatus.pending),
      );
    if (domainKind != null) {
      query.where((t) => t.kind.isIn(_domainKindNamesForName(domainKind.name)));
    }
    return (query..orderBy([(t) => OrderingTerm.asc(t.seq)])).get();
  }

  /// Whether an `updateChat` op that has not yet been confirmed by the server
  /// (pending, in flight, or parked as failed) records a local edit of the
  /// chat's own `params`. This is the evidence a pull needs before it keeps the
  /// local `params` over the server's: a dirty envelope alone only says
  /// something changed locally (a title, a folder), not that the generation
  /// settings did.
  Future<bool> hasPendingParamsEdit(String chatId) =>
      _hasPendingUpdateFlag(chatId, kUpdateChatParamsEditKey);

  /// Whether an `updateChat` op that has not yet been confirmed by the server
  /// (pending, in flight, or parked as failed) records an explicit local choice
  /// of the chat's active branch. A pull needs this before it keeps the local
  /// `currentId` over the server's: a dirty envelope alone only says something
  /// changed locally (a title, a folder), and an unchanged message row says
  /// nothing about which leaf the user picked.
  Future<bool> hasPendingBranchEdit(String chatId) =>
      _hasPendingUpdateFlag(chatId, kUpdateChatBranchEditKey);

  /// Whether an `updateChat` op for [chatId] has not yet been confirmed by the
  /// server (pending, in flight, or parked as failed): a local change the
  /// server may not hold.
  Future<bool> hasUnconfirmedUpdate(String chatId) async =>
      (await _updateOpsFor(chatId)).isNotEmpty;

  /// The messages of chat [chatId] that a `deleteMessages` op has still to
  /// delete on the server (pending, in flight, or parked as failed). The
  /// server's copy may still hold them, and a pull keeps them out.
  Future<Set<String>> unsentMessageDeletes(String chatId) async {
    final ops =
        await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.deleteMessages.name),
            ))
            .get();
    return {
      for (final op in ops)
        if (_decodePayload(op.payload)[kDeleteMessagesIdsKey]
            case final List ids)
          for (final id in ids)
            if (id is String) id,
    };
  }

  /// The answers of chat [chatId] whose turn asks the server to hold its
  /// question ([RequestCompletionPayload.queue]) and has not sent its request
  /// yet. A push leaves them out.
  Future<Set<String>> answersKeptForQueue(String chatId) async {
    final ops =
        await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get();
    return {
      for (final op in ops)
        if (_decodePayload(op.payload) case {
          'queue': true,
          'assistantMessageId': final String id,
        })
          id,
    };
  }

  /// Takes the ask of the turn writing answer [assistantMessageId] in chat
  /// [chatId] to be held ([RequestCompletionPayload.queue]), as its request
  /// is about to go: whether it had one. Once taken, a push carries the
  /// answer again, and no later attempt asks.
  Future<bool> takeQueueAsk(String chatId, String assistantMessageId) {
    return transaction(() async {
      final ops =
          await (select(outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.requestCompletion.name),
              ))
              .get();
      var asked = false;
      for (final op in ops) {
        final payload = _decodePayload(op.payload);
        if (payload['assistantMessageId'] != assistantMessageId ||
            payload['queue'] != true) {
          continue;
        }
        asked = true;
        await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
          OutboxOpsCompanion(
            payload: Value(jsonEncode({...payload}..remove('queue'))),
          ),
        );
      }
      return asked;
    });
  }

  Future<bool> _hasPendingUpdateFlag(String chatId, String flag) async {
    final ops = await _updateOpsFor(chatId);
    return ops.any((op) => _decodePayload(op.payload)[flag] == true);
  }

  Future<List<OutboxOp>> _updateOpsFor(String chatId) =>
      (select(outboxOps)..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.kind.equals(OutboxKind.updateChat.name),
          ))
          .get();

  /// The folders whose opening or closing in the sidebar the server has not
  /// confirmed yet: a `folderUpsert` carrying `isExpanded` that is pending, in
  /// flight or parked. A pull keeps such a folder's local `is_expanded`.
  Future<Set<String>> folderIdsWithUnsentExpandedEdit() async {
    final ops = await (select(
      outboxOps,
    )..where((t) => t.kind.equals(OutboxKind.folderUpsert.name))).get();
    return {
      for (final op in ops)
        if (op.chatId != null &&
            _decodePayload(op.payload).containsKey(kFolderExpandedKey))
          op.chatId!,
    };
  }

  /// All still-owned ops for [chatId] (pending|inFlight, seq ASC).
  /// Used by merge paths that must not enqueue a duplicate while a drain
  /// worker already owns the covering op.
  Future<List<OutboxOp>> activeForChat(
    String chatId, {
    OutboxKind? domainKind,
  }) {
    final query = select(outboxOps)
      ..where(
        (t) =>
            t.chatId.equals(chatId) &
            t.status.isIn(const [OutboxStatus.pending, OutboxStatus.inFlight]),
      );
    if (domainKind != null) {
      query.where((t) => t.kind.isIn(_domainKindNamesForName(domainKind.name)));
    }
    return (query..orderBy([(t) => OrderingTerm.asc(t.seq)])).get();
  }

  // --- coalescing (A3) -----------------------------------------------------

  /// Sentinel busy-key for the chatId-NULL op stream (A2).
  static const String _nullChatKey = '<null>';

  /// Worker busy key for one outbox op. The persisted `chat_id` column stores
  /// chat ids, folder ids, and note ids, so the logical domain must be part of
  /// the key to avoid false blocking across entity types.
  static String busyKeyFor(OutboxOp op) =>
      busyKeyForKindName(op.kind, op.chatId);

  static String busyKeyForKind(OutboxKind kind, String? chatId) =>
      busyKeyForKindName(kind.name, chatId);

  static String busyKeyForKindName(String kindName, String? chatId) {
    return '${_domainNameForKindName(kindName)}:${chatId ?? _nullChatKey}';
  }

  Future<_CoalesceDecision> _coalesce({
    required OutboxKind kind,
    required String? chatId,
    Map<String, dynamic> payload = const {},
  }) async {
    // Every Phase 2 kind carries an entity id in the chatId column (chat id
    // or folder id). With no id there is nothing to coalesce against.
    if (chatId == null) {
      return const _CoalesceDecision(insert: true);
    }

    final pending = await pendingForChat(chatId, domainKind: kind);
    final pendingKinds = {
      for (final op in pending) OutboxKind.fromName(op.kind),
    };

    OutboxOp? newestOfKind(OutboxKind k) {
      OutboxOp? found;
      for (final op in pending) {
        if (OutboxKind.fromName(op.kind) == k) found = op;
      }
      return found;
    }

    switch (kind) {
      case OutboxKind.updateChat:
        // §7.2: createChat+updateChat collapse into the create; consecutive
        // updateChat collapse to newest. Both survivors reconstruct live rows
        // at push time, so the newest committed state is pushed regardless.
        // Refresh the surviving create's contentHash too; crash-heal matches
        // the server-created chat against the CURRENT rows pushCreateChat will
        // POST.
        //
        // Not a create whose chat already has its server id: it reached the
        // server, and run again it sends nothing (`PushSync.pushCreateChat`),
        // so the edit needs an update of its own, and the create's
        // fingerprint must stay the snapshot it sent.
        final create = chatId.startsWith('local:')
            ? newestOfKind(OutboxKind.createChat)
            : null;
        if (create != null) {
          return _CoalesceDecision(
            insert: false,
            survivorSeq: create.seq,
            mergedContentHash: await _currentCreateChatContentHash(chatId),
          );
        }
        final update = newestOfKind(OutboxKind.updateChat);
        if (update != null) {
          // The survivor keeps any params-edit evidence it already carries; a
          // later title-only update must not erase it.
          return _CoalesceDecision(
            insert: false,
            survivorSeq: update.seq,
            mergedPayload: payload.isEmpty
                ? null
                : <String, dynamic>{..._decodePayload(update.payload), ...payload},
          );
        }
        return const _CoalesceDecision(insert: true);

      case OutboxKind.createChat:
        // Fresh local id: there can be no prior pending op for it.
        assert(
          pending.isEmpty,
          'createChat enqueued for a chatId with pending ops: $chatId',
        );
        return const _CoalesceDecision(insert: true);

      case OutboxKind.deleteChat:
        // Annihilates EVERY earlier pending op for this chat.
        final priorDelete = newestOfKind(OutboxKind.deleteChat);
        // A create whose chat already has its server id reached the server
        // (its done mark was lost, and run again it sends nothing): the
        // server copy must be deleted too, or the next pull brings it back.
        if (chatId.startsWith('local:') &&
            pendingKinds.contains(OutboxKind.createChat)) {
          // Never reached the server ⇒ pure local drop: delete all pending,
          // emit no deleteChat op.
          return _CoalesceDecision(
            insert: false,
            deletions: [for (final op in pending) op.seq],
          );
        }
        return _CoalesceDecision(
          insert: priorDelete == null,
          survivorSeq: priorDelete?.seq,
          deletions: [
            for (final op in pending)
              if (OutboxKind.fromName(op.kind) != OutboxKind.deleteChat) op.seq,
          ],
        );

      case OutboxKind.requestCompletion:
      case OutboxKind.deleteMessages:
        // Never coalesced; ordered after preceding ops by seq (A3).
        return const _CoalesceDecision(insert: true);

      case OutboxKind.folderUpsert:
        // folderUpsert coalesces among itself only, keyed by folderId (== the
        // chatId column). A pending folderDelete is kept (re-create after
        // delete preserves order).
        final upsert = newestOfKind(OutboxKind.folderUpsert);
        if (upsert != null) {
          final priorPayload = _decodePayload(upsert.payload);
          final merged = <String, dynamic>{...priorPayload, ...payload};
          // The server merges `data` and `meta` key by key, so two pending
          // patches to different keys must both reach it. A newer map that
          // replaced the older one would drop the earlier patch.
          for (final key in const ['data', 'meta']) {
            final older = priorPayload[key];
            final newer = payload[key];
            if (older is Map && newer is Map) {
              merged[key] = <String, dynamic>{...older, ...newer};
            }
          }
          if (priorPayload['createIfAbsent'] == true) {
            merged['createIfAbsent'] = true;
          }
          return _CoalesceDecision(
            insert: false,
            survivorSeq: upsert.seq,
            mergedPayload: merged,
          );
        }
        return const _CoalesceDecision(insert: true);

      case OutboxKind.folderDelete:
        // As for chats and notes: a create whose folder already has its
        // server id reached the server. Its op keeps the local id in its
        // payload (the remap rewrites only the op's folder id), so the
        // folder id the delete names decides, or the next pull brings the
        // folder back.
        final hasLocalCreate =
            chatId.startsWith('local:') && pending.any(_isLocalFolderCreate);
        final priorDelete = newestOfKind(OutboxKind.folderDelete);
        return _CoalesceDecision(
          // A brand-new local folderUpsert means the folder never reached the
          // server ⇒ drop both, emit nothing. Otherwise emit one delete, reusing
          // an existing pending delete if present.
          insert: !hasLocalCreate && priorDelete == null,
          survivorSeq: priorDelete?.seq,
          deletions: [
            for (final op in pending)
              if (OutboxKind.fromName(op.kind) == OutboxKind.folderUpsert)
                op.seq,
          ],
        );

      // ---- Phase 5 notes (CDT-RFC-001 D-11) ----
      case OutboxKind.noteCreate:
        // Fresh local note id: there can be no prior pending op for it.
        assert(
          pending.isEmpty,
          'noteCreate enqueued for a noteId with pending ops: $chatId',
        );
        return const _CoalesceDecision(insert: true);

      case OutboxKind.noteUpdate:
        if (pendingKinds.contains(OutboxKind.noteDelete)) {
          return const _CoalesceDecision(insert: false);
        }
        // createChat-analog: a pending noteCreate reconstructs the live row at
        // push (note_mapper builds title+data from the row), so it already
        // carries the latest title/data. Refresh the surviving create's
        // contentHash too; crash-heal matches the server-created note against
        // the CURRENT row content that pushNoteCreate will POST.
        //
        // As for chats: not a create whose note already has its server id.
        // It reached the server, and run again it sends nothing
        // (`NotePushSync.pushNoteCreate`), so the edit needs its own update.
        final create = chatId.startsWith('local:')
            ? newestOfKind(OutboxKind.noteCreate)
            : null;
        if (create != null) {
          final note = await attachedDatabase.notesDao.getNote(chatId);
          if (note == null) {
            throw StateError('pending noteCreate without note row: $chatId');
          }
          return _CoalesceDecision(
            insert: false,
            survivorSeq: create.seq,
            mergedContentHash: noteCreateContentHashFromRow(note),
          );
        }
        // Consecutive noteUpdate collapse to the newest, MERGING patch maps.
        // Keep an older `data` key only while the live row still has dirtyData;
        // an intervening pull may have cleared that axis before a title-only
        // edit enqueues the replacement op.
        final priorUpdate = newestOfKind(OutboxKind.noteUpdate);
        if (priorUpdate != null) {
          final merged = <String, dynamic>{
            ..._decodePayload(priorUpdate.payload),
            ...payload,
          };
          if (!payload.containsKey('data')) {
            final note = await attachedDatabase.notesDao.getNote(chatId);
            if (note != null && !note.dirtyData) {
              merged.remove('data');
            }
          }
          return _CoalesceDecision(
            insert: false,
            survivorSeq: priorUpdate.seq,
            mergedPayload: merged,
          );
        }
        return const _CoalesceDecision(insert: true);

      case OutboxKind.notePin:
        if (pendingKinds.contains(OutboxKind.noteDelete)) {
          return _CoalesceDecision(
            insert: false,
            deletions: [
              for (final op in pending)
                if (OutboxKind.fromName(op.kind) != OutboxKind.noteDelete)
                  op.seq,
            ],
          );
        }
        // Pin lives on its own axis (dedicated /pin endpoint). Coalesce among
        // itself: the newest desired-state wins (the row already holds it).
        final pin = newestOfKind(OutboxKind.notePin);
        if (pin != null) {
          return _CoalesceDecision(
            insert: false,
            survivorSeq: pin.seq,
            mergedPayload: payload,
          );
        }
        return const _CoalesceDecision(insert: true);

      case OutboxKind.noteDelete:
        // Annihilates EVERY earlier pending op for this note.
        final priorDelete = newestOfKind(OutboxKind.noteDelete);
        // As for chats: a create whose note already has its server id reached
        // the server, so the server copy must be deleted too.
        if (chatId.startsWith('local:') &&
            pendingKinds.contains(OutboxKind.noteCreate)) {
          // Never reached the server ⇒ pure local drop: delete all pending,
          // emit no noteDelete op. NotesDao.tombstoneWithOutbox removes the
          // local note row inline after this returns -1.
          return _CoalesceDecision(
            insert: false,
            deletions: [for (final op in pending) op.seq],
          );
        }
        return _CoalesceDecision(
          insert: priorDelete == null,
          survivorSeq: priorDelete?.seq,
          deletions: [
            for (final op in pending)
              if (OutboxKind.fromName(op.kind) != OutboxKind.noteDelete) op.seq,
          ],
        );
    }
  }

  /// A pending folderUpsert that creates a brand-new local folder
  /// (`createIfAbsent` true AND a `local:` folderId): never created remotely,
  /// so a folderDelete should annihilate it locally (A3).
  static bool _isLocalFolderCreate(OutboxOp op) {
    if (OutboxKind.fromName(op.kind) != OutboxKind.folderUpsert) return false;
    final payload = _decodePayload(op.payload);
    final createIfAbsent = payload['createIfAbsent'] == true;
    final folderId = payload['folderId'];
    final isLocal = folderId is String && folderId.startsWith('local:');
    return createIfAbsent && isLocal;
  }

  static String _domainNameForKindName(String kindName) {
    final kind = OutboxKind.fromName(kindName);
    if (kind == null) return kindName;
    if (kind.isFolderKind) return 'folder';
    if (kind.isNoteKind) return 'note';
    return 'chat';
  }

  static List<String> _domainKindNamesForName(String kindName) {
    final kind = OutboxKind.fromName(kindName);
    if (kind == null) return [kindName];
    if (kind.isFolderKind) {
      return const [
        OutboxKind.folderUpsert,
        OutboxKind.folderDelete,
      ].map((kind) => kind.name).toList();
    }
    if (kind.isNoteKind) {
      return const [
        OutboxKind.noteCreate,
        OutboxKind.noteUpdate,
        OutboxKind.noteDelete,
        OutboxKind.notePin,
      ].map((kind) => kind.name).toList();
    }
    return const [
      OutboxKind.createChat,
      OutboxKind.updateChat,
      OutboxKind.deleteChat,
      OutboxKind.requestCompletion,
      OutboxKind.deleteMessages,
    ].map((kind) => kind.name).toList();
  }

  Future<String?> _currentCreateChatContentHash(String chatId) async {
    final chat = await attachedDatabase.chatsDao.getChat(chatId);
    if (chat == null) return null;
    final messages = await attachedDatabase.messagesDao.getForChat(chatId);
    return createChatContentHash(chatRowsFromDb(chat, messages));
  }

  static Map<String, dynamic> _decodePayload(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return <String, dynamic>{};
  }

  // --- payload validation (A1) ---------------------------------------------

  void _validatePayload(
    OutboxKind kind,
    Map<String, dynamic> payload,
    String? contentHash,
  ) {
    switch (kind) {
      case OutboxKind.createChat:
        _require(payload.isEmpty, 'createChat payload must be empty');
        _require(
          contentHash != null,
          'createChat requires a contentHash fingerprint',
        );
        break;
      case OutboxKind.updateChat:
        // Rows are rebuilt at push time, so the payload carries no data. The
        // optional flags only record that the chat's own `params` were edited
        // or its active branch was chosen locally, which a pull needs to know
        // to keep them.
        _require(
          payload.entries.every(
            (entry) =>
                kUpdateChatEditFlagKeys.contains(entry.key) &&
                entry.value == true,
          ),
          'updateChat payload must be empty or only flag a params or '
          'branch edit',
        );
        break;
      case OutboxKind.deleteChat:
        _require(payload.isEmpty, '${kind.name} payload must be empty');
        break;
      case OutboxKind.requestCompletion:
        _require(
          payload['assistantMessageId'] is String,
          'requestCompletion.assistantMessageId must be a String',
        );
        _require(
          payload['model'] is String,
          'requestCompletion.model must be a String',
        );
        _require(
          payload['toolIds'] is List,
          'requestCompletion.toolIds must be a List',
        );
        break;
      case OutboxKind.folderUpsert:
        _require(
          payload['folderId'] is String,
          'folderUpsert.folderId must be a String',
        );
        _require(
          payload['createIfAbsent'] is bool,
          'folderUpsert.createIfAbsent must be a bool',
        );
        break;
      case OutboxKind.folderDelete:
        _require(
          payload['folderId'] is String,
          'folderDelete.folderId must be a String',
        );
        break;
      // ---- Phase 5 notes (CDT-RFC-001 D-11) ----
      case OutboxKind.noteCreate:
        // Empty payload: title/data reconstructed from the row at push
        // (note_mapper), mirroring createChat/deleteChat (§3.iii).
        _require(payload.isEmpty, 'noteCreate payload must be empty');
        _require(
          contentHash != null,
          'noteCreate requires a contentHash fingerprint',
        );
        break;
      case OutboxKind.noteDelete:
        _require(payload.isEmpty, 'noteDelete payload must be empty');
        break;
      case OutboxKind.noteUpdate:
        // Carries the patch map; `title` is ALWAYS present (WARNING B: the
        // router's NoteForm requires it, and the merge union must never lose it).
        _require(
          payload['title'] is String,
          'noteUpdate.title must be a String',
        );
        break;
      case OutboxKind.notePin:
        _require(payload['desired'] is bool, 'notePin.desired must be a bool');
        break;
      case OutboxKind.deleteMessages:
        final ids = payload[kDeleteMessagesIdsKey];
        _require(
          ids is List && ids.isNotEmpty && ids.every((id) => id is String),
          'deleteMessages.$kDeleteMessagesIdsKey must be a non-empty String '
          'list',
        );
        break;
    }
  }

  void _require(bool condition, String message) {
    if (!condition) {
      DebugLogger.error(message, scope: 'outbox/drain');
      throw ArgumentError(message);
    }
  }
}

/// Outcome of [OutboxDao._coalesce]: whether to insert the new op, the seqs to
/// delete (always pending-only), and the surviving seq when collapsed.
class _CoalesceDecision {
  const _CoalesceDecision({
    required this.insert,
    this.deletions = const [],
    this.survivorSeq,
    this.mergedPayload,
    this.mergedContentHash,
  });

  final bool insert;
  final List<int> deletions;
  final int? survivorSeq;

  /// When non-null, the surviving op's payload is rewritten to this merged map.
  final Map<String, dynamic>? mergedPayload;

  /// When non-null, the surviving op's content hash is refreshed.
  final String? mergedContentHash;
}
