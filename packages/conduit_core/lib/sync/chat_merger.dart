/// Pure three-way merge of a server chat blob against local rows
/// (CDT-RFC-001 §7.4). Intentionally free of drift and Flutter imports so it
/// can be unit-tested as plain Dart: the I/O, locking, and one-transaction
/// persistence all live in `PullSync` / `ChatsDao.mergeServerChat`.
///
/// The server (§3.iii) has NO concurrency control and applies a shallow
/// top-level blob merge, so conflict detection/resolution is 100% client-side.
/// This function decides, per the §7.4 case table, what the merged chat looks
/// like; it never advances the merge base on a three-way (the base advances
/// only when the subsequent push's `response.updated_at` lands, REQ 4).
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show comparableAssistantBody;

import '../database/mappers/chat_blob_mapper.dart';
import '../models/chat_comparison.dart'
    show
        kEndUnknownMetadataKey,
        kStoppedHereMetadataKey,
        kWrittenHereMetadataKey;
import '../services/answer_copies.dart'
    show
        answerParts,
        hasAnswerPart,
        storedAnswerHoldsMoreThan,
        storedAnswerShows,
        storedAnswerShowsAnything,
        storedOutput;
import '../services/answer_landing.dart';
import 'chat_update_edits.dart';
import 'refused_answers.dart';

/// Which §7.4 branch produced a [ChatMergeResult].
enum MergeOutcome {
  /// `S.updatedAt == base`: no remote delta. Rows untouched; a still-dirty
  /// local is (re)asserted for push. This is the 5s-overlap-window no-op.
  noRemoteChange,

  /// `S.updatedAt > base && !dirty`: replace local rows wholesale with server.
  fastForward,

  /// `S.updatedAt > base && dirty`: the three-way reconcile.
  threeWay,
}

/// Outcome of [mergeChat]: the rows to persist plus the bookkeeping `PullSync`
/// needs to write the DB and decide whether to enqueue a push.
class ChatMergeResult {
  const ChatMergeResult({
    required this.merged,
    required this.mustPush,
    required this.outcome,
    required this.newServerUpdatedAt,
    required this.dirtyMessageIds,
  });

  /// Rows to persist, keyed by the server chat id.
  final ChatRows merged;

  /// True when the merged result diverges from the server blob and so must be
  /// pushed (enqueue `updateChat`, keep the chat row `dirty`).
  final bool mustPush;

  /// For logging / asserts / tests.
  final MergeOutcome outcome;

  /// `B'` to write into `chats.serverUpdatedAt`. Advances to `S.updatedAt`
  /// ONLY on a fast-forward; on a three-way it stays at `base` (the push
  /// advances it later). On no-remote-change it stays at `base`.
  final int newServerUpdatedAt;

  /// Ids of [merged] messages that remain locally dirty (survived from the
  /// local side). On fast-forward this is empty; on no-remote-change it is the
  /// passed-in set unchanged; on three-way it is the subset of survivors that
  /// came from the dirty-local side. `PullSync` writes these rows `dirty=true`.
  final Set<String> dirtyMessageIds;
}

/// What `ChatsDao.mergeServerChat` reports back to `PullSync` after writing
/// the merge result: the [MergeOutcome] (for logging) and whether the merged
/// rows diverge from the server and so need a push (REQ 4). Lives here so the
/// DAO and `PullSync` share one type without a drift import in this library.
class ChatMergeWriteResult {
  const ChatMergeWriteResult({
    required this.outcome,
    required this.mustPush,
    this.staleRead = false,
    this.deletedHere = false,
  });

  final MergeOutcome outcome;
  final bool mustPush;

  /// The server's copy was older than the base -- read before a push of the
  /// chat landed -- so none of it was stored: not its rows, nor the tags,
  /// share link and model list beside them, which may since have changed on
  /// the server without moving its `updated_at`. The chat wants reading
  /// again.
  final bool staleRead;

  /// The chat was deleted on this device after the copy was read, so none of
  /// it was stored, and there is nothing to read again.
  final bool deletedHere;

  bool get stored => !staleRead && !deletedHere;
}

/// Three-way merge of [server] against [local] given merge base [base]
/// (CDT-RFC-001 §7.4). PURE — no I/O, no clock, no drift.
///
/// [local] carries per-row dirty out-of-band: [chatEnvelopeDirty] is the
/// chat row's `dirty` flag and [dirtyMessageIds] is the set of local message
/// ids whose row is `dirty=true` (`ChatRows`/`MessageRowData` have no dirty
/// field). [base] is `chats.serverUpdatedAt`, which is non-null for every
/// merge target (the only null-base rows are pre-remap `local:` chats, which
/// the pull crash-heal intercepts before this is reached); passing a value
/// where `server.chat.updatedAt < base` is a programming error.
///
/// [localParamsEdited] is explicit evidence (a not-yet-confirmed `updateChat`
/// op flagged as a params edit) that the local copy of the chat's own `params`
/// is an unpushed edit. Only then do the local `params` win a three-way merge;
/// a dirty envelope from an unrelated change (a title, a folder) keeps the
/// server's `params`, so it cannot overwrite another client's newer settings.
///
/// [localBranchChosen] is the same kind of evidence for the active branch: a
/// not-yet-confirmed `updateChat` op flagged as an explicit branch choice. Only
/// then does the local `currentId` win a three-way merge without a dirty
/// message. Without it the server's leaf wins, so a dirty envelope from a title
/// or folder change accepts another client's newer branch.
///
/// [textsNotChanged] are those of [dirtyMessageIds] whose text is the one the
/// server last gave: only something beside it was changed here, and they take
/// the server's.
ChatMergeResult mergeChat({
  required ChatRows server,
  required ChatRows local,
  required int base,
  required bool chatEnvelopeDirty,
  required Set<String> dirtyMessageIds,
  ChatUpdateEdits? edits,
  bool localParamsEdited = false,
  bool localBranchChosen = false,
  Set<String> textsNotChanged = const {},
}) {
  final serverUpdatedAt = server.chat.updatedAt;
  final dirty = chatEnvelopeDirty || dirtyMessageIds.isNotEmpty;

  // Case 1 — no remote change (also the 5s-overlap-window re-merge). Rows are
  // left untouched; only re-assert push if still dirty. IDEMPOTENT.
  if (serverUpdatedAt == base) {
    // It can have ended within the second of the date.
    final whole = {
      for (final message in server.messages)
        if (message.payload['done'] == true) message.id,
    };
    return ChatMergeResult(
      merged: local,
      // An answer the server may still write waits until it has.
      mustPush:
          chatEnvelopeDirty ||
          local.messages.any(
            (message) =>
                dirtyMessageIds.contains(message.id) &&
                (whole.contains(message.id) ||
                    !_isMarked(message, kEndUnknownMetadataKey)),
          ),
      outcome: MergeOutcome.noRemoteChange,
      newServerUpdatedAt: base,
      dirtyMessageIds: dirtyMessageIds,
    );
  }

  assert(
    serverUpdatedAt > base,
    'mergeChat: server.updatedAt ($serverUpdatedAt) < base ($base) — '
    'a merge base must never lead the server clock (REQ 5).',
  );

  // Defensive release-mode fallback for serverUpdatedAt < base (should be
  // impossible; the assert above surfaces it in tests). Mirrors
  // resolveNoteMerge's `<= base` handling: leave local rows UNTOUCHED rather
  // than fast-forwarding with a stale server snapshot, which would also regress
  // the merge base below its previous value.
  if (serverUpdatedAt < base) {
    return ChatMergeResult(
      merged: local,
      mustPush: dirty,
      outcome: MergeOutcome.noRemoteChange,
      newServerUpdatedAt: base,
      dirtyMessageIds: dirtyMessageIds,
    );
  }

  // Case 2 — fast-forward: remote changed, nothing local is dirty. Replace
  // local rows wholesale with the server blob.
  if (!dirty) {
    return ChatMergeResult(
      merged: withAnswersFinishedHere(server, local.messages),
      mustPush: false,
      outcome: MergeOutcome.fastForward,
      newServerUpdatedAt: serverUpdatedAt,
      dirtyMessageIds: const <String>{},
    );
  }

  // Case 3 — three-way reconcile.
  return _threeWay(
    server: server,
    local: local,
    base: base,
    chatEnvelopeDirty: chatEnvelopeDirty,
    dirtyMessageIds: dirtyMessageIds,
    edits: edits,
    localParamsEdited: edits?.params ?? localParamsEdited,
    localBranchChosen: edits?.branch ?? localBranchChosen,
    textsNotChanged: textsNotChanged,
  );
}

ChatMergeResult _threeWay({
  required ChatRows server,
  required ChatRows local,
  required int base,
  required bool chatEnvelopeDirty,
  required Set<String> dirtyMessageIds,
  required ChatUpdateEdits? edits,
  required bool localParamsEdited,
  required bool localBranchChosen,
  required Set<String> textsNotChanged,
}) {
  final serverById = <String, MessageRowData>{
    for (final m in server.messages) m.id: m,
  };
  final localById = <String, MessageRowData>{
    for (final m in local.messages) m.id: m,
  };

  // (a) MESSAGES — union by id over server ∪ local.
  //
  // Iteration order is deterministic and rowsToBlob-friendly: first every
  // local message in its existing order (so survivors keep their relative
  // order), then server-only inserts in server map order. orderIndex is
  // reassigned in iteration order below so rowsToBlob ordering stays stable.
  final survivors = <MessageRowData>[];
  final survivingDirtyIds = <String>{};

  // Local side first (preserves local relative ordering).
  for (final localMsg in local.messages) {
    final id = localMsg.id;
    if (dirtyMessageIds.contains(id) &&
        !cutOffGivesWay(localMsg, serverById[id])) {
      // Dirty local always wins (both-sides or local-only-new), keeping a
      // compaction summary the server wrote on it since, and its text where
      // that wasn't changed here.
      final kept = _withServerSummary(localMsg, serverById[id]);
      survivors.add(
        textsNotChanged.contains(id)
            ? _withServerText(kept, serverById[id])
            : kept,
      );
      survivingDirtyIds.add(id);
    } else if (serverById[id] case final serverMsg?) {
      // Clean and present on server: server wins.
      survivors.add(_finishedHereOver(localMsg, serverMsg) ?? serverMsg);
    }
    // else: clean, local-only → remotely deleted → drop.
  }

  // Server-only inserts (id present in S but not in L), in server map order.
  for (final serverMsg in server.messages) {
    if (!localById.containsKey(serverMsg.id)) {
      survivors.add(serverMsg);
    }
  }

  // (a.5) ANCESTOR REACHABILITY — a survivor whose parent was DROPPED (a clean
  // local ancestor the server deleted) would otherwise carry a dangling
  // parentId, orphaning a locally-dirty descendant into an unreachable branch.
  // Re-attach each such survivor to its nearest surviving ancestor by walking
  // the ORIGINAL parent chain upward (→ null/root when none survives), so the
  // rebuilt tree stays fully connected. Done BEFORE deriving childrenIds so the
  // rewrite sees the corrected parents (§7.4; keeps treeIsConsistent).
  final originalParentOf = <String, String?>{
    for (final m in local.messages) m.id: m.parentId,
    for (final m in server.messages) m.id: m.parentId,
  };
  // A copy with no history holds its messages in its top-level list, the
  // parents a turn sent there names until a push writes them a history. One
  // whose parent left that list keeps the id: it is read, and pushed, under
  // the list's last entry (ChatRows.withHistoryFromMessagesList), not as a
  // first message.
  final listIds = server.messagesListIds;
  final survivorIds0 = {for (final m in survivors) m.id, ...listIds};
  final reattached = <MessageRowData>[
    for (final m in survivors)
      _withParent(
        m,
        _nearestSurvivingAncestor(m.parentId, originalParentOf, survivorIds0) ??
            (listIds.isEmpty ? null : m.parentId),
      ),
  ];

  // Reassign orderIndex in survivor (= deterministic) order so rowsToBlob
  // emits messages in a stable sequence after adds/drops.
  final reindexed = <MessageRowData>[
    for (var i = 0; i < reattached.length; i++)
      _withOrderIndex(reattached[i], i),
  ];

  // (b) CHILDREN REWRITE — rebuild childrenIds from parentId for EVERY
  // survivor (§7.4: childrenIds are derived, never merged). rowsToBlob
  // round-trips payload verbatim, so a stale childrenIds inside a surviving
  // payload would otherwise be wrong after an add/drop.
  final merged = <MessageRowData>[
    for (final m in reindexed) withDerivedChildren(m, reindexed),
  ];

  // (c) currentMessageId — local if any local message is dirty or the user
  // explicitly chose a branch (evidence, not a dirty envelope), else server.
  // Then clamp to a surviving id (defensive; keeps treeIsConsistent).
  final survivorIds = {for (final m in merged) m.id};
  final preferLocalCurrent = dirtyMessageIds.isNotEmpty || localBranchChosen;
  var currentId = preferLocalCurrent
      ? local.chat.currentMessageId
      : server.chat.currentMessageId;
  var currentFromLocal = preferLocalCurrent;
  if (currentId == null || !survivorIds.contains(currentId)) {
    // Fall back to server's choice, then to the deepest leaf of the active
    // branch.
    final serverCurrent = server.chat.currentMessageId;
    if (serverCurrent != null && survivorIds.contains(serverCurrent)) {
      currentId = serverCurrent;
      currentFromLocal = false;
    } else {
      currentId = _deepestLeaf(merged);
      currentFromLocal = false;
    }
  }

  // historyHadCurrentId follows whichever side won currentId.
  final historyHadCurrentId = currentFromLocal
      ? local.historyHadCurrentId
      : server.historyHadCurrentId;

  // Older queues have no field list and used the whole dirty envelope.
  bool keep(bool? edited) => chatEnvelopeDirty && (edited ?? true);
  final mergedChat = ChatRowData(
    id: server.chat.id,
    title: keep(edits?.title) ? local.chat.title : server.chat.title,
    folderId: keep(edits?.folder) ? local.chat.folderId : server.chat.folderId,
    pinned: keep(edits?.pin) ? local.chat.pinned : server.chat.pinned,
    archived: keep(edits?.holdsArchive(local.chat.folderId))
        ? local.chat.archived
        : server.chat.archived,
    currentMessageId: currentId,
    // (f) createdAt is immutable → keep server's. updatedAt stays at base's
    // worth of local-ness: the merged row is dirty and will be re-pushed; B is
    // unchanged here, and the local updatedAt is preserved so a subsequent push
    // sends the freshest local envelope clock.
    createdAt: server.chat.createdAt,
    updatedAt: local.chat.updatedAt,
    // (e) rawExtra — server wholesale (server newer by definition), EXCEPT the
    // chat's own `params` when there is evidence of an unpushed local edit of
    // them. Otherwise a completion that bumps the server clock before the edit
    // is pushed would silently discard the edit and push the old params back.
    // A dirty envelope alone is not that evidence: a title-only change must not
    // push this client's stale params over another client's newer ones.
    rawExtra: <String, dynamic>{
      ...server.chat.rawExtra,
      if (edits?.models == true && local.chat.rawExtra.containsKey('models'))
        'models': local.chat.rawExtra['models'],
      if (chatEnvelopeDirty &&
          localParamsEdited &&
          local.chat.rawExtra.containsKey('params'))
        'params': local.chat.rawExtra['params'],
    },
  );

  return ChatMergeResult(
    merged: ChatRows(
      chat: mergedChat,
      messages: merged,
      // (e) blob bookkeeping — SERVER wholesale, EXCEPT historyHadCurrentId.
      unmappableMessages: server.unmappableMessages,
      unmappableMessageOrder: server.unmappableMessageOrder,
      blobHadTitle: server.blobHadTitle,
      blobTitleValue: server.blobTitleValue,
      blobHadHistory: server.blobHadHistory,
      historyHadMessages: server.historyHadMessages,
      historyHadCurrentId: historyHadCurrentId,
      historyExtra: server.historyExtra,
    ),
    mustPush: true,
    outcome: MergeOutcome.threeWay,
    // (g) B does NOT advance on a three-way.
    newServerUpdatedAt: base,
    dirtyMessageIds: survivingDirtyIds,
  );
}

/// [server] with each answer in [local] that is kept over the server's copy of
/// it ([_finishedHereOver]); [server] itself when there is none, so a
/// clean chat still takes the server's rows wholesale.
ChatRows withAnswersFinishedHere(
  ChatRows server,
  Iterable<MessageRowData> local,
) {
  final localById = {for (final m in local) m.id: m};
  var kept = false;
  final messages = <MessageRowData>[];
  for (final message in server.messages) {
    final mine = localById[message.id];
    final own = mine == null ? null : _finishedHereOver(mine, message);
    messages.add(own ?? message);
    kept |= own != null;
  }
  return kept ? server.withMessages(messages) : server;
}

/// Whether an answer still being written in [local] has ended in [server], a copy
/// that can be dated as the one [local] is from: Open WebUI counts whole seconds.
bool endsAnswerOf(
  Iterable<MessageRowData> local,
  Iterable<MessageRowData> server,
) {
  final written = {
    for (final message in local)
      if (message.role == 'assistant' &&
          // The second is how this device stores an answer it asked for.
          (message.payload['done'] == false ||
              message.payload['done'] == null &&
                  message.payload['isStreaming'] == true))
        message.id,
  };
  return written.isNotEmpty &&
      server.any(
        (message) =>
            written.contains(message.id) && savedAnswerFinished(message.payload),
      );
}

/// [local], an answer finished here, as it goes over [server], the server's copy
/// of it, or null when that replaces it: [local] itself where it is kept
/// ([_keepsAnswerFinishedHere]). Of one that may still be written
/// ([kEndUnknownMetadataKey]) the server's longer text is taken, and what is
/// said of it here stays.
MessageRowData? _finishedHereOver(MessageRowData local, MessageRowData server) {
  if (_keepsAnswerFinishedHere(local, server)) return answerAt(local, server);
  if (local.role != 'assistant') return null;
  if (!_isMarked(local, kEndUnknownMetadataKey) ||
      server.payload['done'] == true) {
    return _withFollowUpsTold(local, server);
  }
  return answerAt(server, server)
    ..payload.addAll({
      'done': true,
      'isStreaming': false,
      'error': ?local.payload['error'],
      'metadata': <String, dynamic>{
        if (server.payload['metadata'] case final Map metadata)
          for (final entry in metadata.entries) '${entry.key}': entry.value,
        kEndUnknownMetadataKey: true,
      },
    });
}

/// [server] with the follow-up questions [local] has, or null where it needs none of
/// them. Open WebUI tells of them before it saves them: a copy read in between lacks
/// them. The page keeps them the same way, for the same words, wherever a copy has
/// those; its reasoning and tools are written differently from one copy to another.
MessageRowData? _withFollowUpsTold(MessageRowData local, MessageRowData server) {
  final told = local.payload['followUps'];
  final saved = server.payload['followUps'] ?? server.payload['follow_ups'];
  if (told is! List ||
      told.isEmpty ||
      saved is List && saved.isNotEmpty ||
      _wordsOf(local) != _wordsOf(server)) {
    return null;
  }
  return answerAt(server, server)..payload['followUps'] = told;
}

String _wordsOf(MessageRowData row) => comparableAssistantBody(
  storedAnswerShows(row.content, storedOutput(row.payload)),
).trim();

/// Whether [local], an answer that is finished here, or that this device refused
/// to ask for, is kept over [server], the server's copy of it.
///
/// A finished copy is the answer, however few words it has: a filter on the
/// server or an edit made it so. But for one with nothing in it at all
/// ([_isLeftEmpty]).
///
/// One that is not finished only says how far the server was, and counts where it
/// holds more. Open WebUI saves an answer empty as its task starts, and its text
/// once the task ends: a Stop the server never took (conduitd's client cut at
/// quit, the server out of reach), or a task that died, leaves that copy for good.
/// One with some of the words is left by an old tab that saved the whole chat, or
/// by a server that saves while it writes. Of a refused answer the server only ever
/// gets the empty copy ([ChatRowsForServer.withRefusedAnswersWaiting]): why is told
/// here alone, until an answer lands there, if only as output, a file or an error.
/// Over text finished here those do not count: a task saves some of them before its
/// text, and may have died then.
///
/// A copy that does not say whether it is finished, as in an old chat, replaces the
/// answer once it has text, but for one that ended here alone: only this device
/// knows that it did.
/// One this device writes, or was cut off in, stays over a copy that says nothing newer
/// ([isOwnRun]).
bool _keepsAnswerFinishedHere(MessageRowData local, MessageRowData server) {
  if (local.role != 'assistant') return false;
  if (isOwnRun(local, server)) return true;
  if (local.payload['done'] != true) return false;
  final done = server.payload['done'];
  if (done == true) return _isLeftEmpty(server) && _showsSomething(local);
  if (server.content.isEmpty) {
    return local.content.isNotEmpty ||
        (isRefusedHere(local)
            ? !savedAnswerLanded(server.payload)
            : _showsSomething(local) && !_holdsMore(server, local)) ||
        _endedHereAlone(local) && !_holdsMore(server, local);
  }
  return (done == false || _endedHereAlone(local)) &&
      !_holdsMore(server, local);
}

/// Whether [server]'s copy of an answer is finished and has nothing in it, nor
/// says that it was emptied (`originalContent`): Open WebUI could not save the answer
/// as it ended, and a later Stop in the chat finished what was stored.
bool _isLeftEmpty(MessageRowData server) =>
    server.content.trim().isEmpty &&
    server.payload['originalContent'] == null &&
    server.payload['error'] == null &&
    !answerParts.any((part) => hasAnswerPart(server.payload, part));

/// Whether [row]'s answer has anything to show: something of itself, or why it
/// failed. Why it ended is a guess where the end isn't known.
bool _showsSomething(MessageRowData row) =>
    storedAnswerShowsAnything(row.content, row.payload) ||
    row.payload['error'] != null && !_isMarked(row, kEndUnknownMetadataKey);

bool _holdsMore(MessageRowData server, MessageRowData local) =>
    storedAnswerHoldsMoreThan(
      server.content,
      storedOutput(server.payload),
      local.content,
      storedOutput(local.payload),
    );

/// Whether [server]'s copy goes over [local], an answer this device was cut off in
/// ([kWrittenHereMetadataKey]): another run wrote it since, or it has its end.
bool cutOffGivesWay(MessageRowData local, MessageRowData? server) =>
    server != null &&
    local.payload['done'] == true &&
    _isMarked(local, kWrittenHereMetadataKey) &&
    !isOwnRun(local, server);

/// Whether [local] is an answer of a run of this device's, and [server]'s copy says
/// nothing newer: it is that run's own as sent before, or an earlier run's. A run
/// writes the time it began with its answer, and keeps it. The words can't tell: a
/// new run begins with none, and thoughts sent half way end with a tag of their own.
bool isOwnRun(MessageRowData local, MessageRowData server) {
  if (!_isMarked(local, kWrittenHereMetadataKey)) return false;
  final (ours, theirs) = (local.payload['timestamp'], server.payload['timestamp']);
  if (ours is! num || theirs is! num) return false;
  return theirs < ours || theirs == ours && server.payload['done'] != true;
}

bool _endedHereAlone(MessageRowData row) =>
    _isMarked(row, kStoppedHereMetadataKey) ||
    _isMarked(row, kEndUnknownMetadataKey);

bool _isMarked(MessageRowData row, String key) =>
    switch (row.payload['metadata']) {
      final Map metadata => metadata[key] == true,
      _ => false,
    };

/// The payload keys that place a message in the graph.
const _graphKeys = {'parentId', 'childrenIds', 'timestamp'};

/// [copy]'s answer, its text and state, where [place] has it in the graph:
/// [place]'s parent, children and order, a graph key [place] leaves out
/// included.
///
/// When one copy of an answer is taken over another, the tree being written
/// decides where it sits. A pull writes the server's tree, so an answer kept
/// from this device goes where the server has it; a push writes this device's
/// tree, so the server's answer goes where this device has it, with a
/// follow-up sent here since under it. The other side's children are never
/// added: they are not in the tree being written, so naming them would leave
/// an id that points nowhere.
MessageRowData answerAt(MessageRowData copy, MessageRowData place) =>
    MessageRowData(
      id: place.id,
      chatId: place.chatId,
      parentId: place.parentId,
      role: copy.role,
      content: copy.content,
      model: copy.model ?? place.model,
      createdAt: place.createdAt,
      orderIndex: place.orderIndex,
      payload: <String, dynamic>{
        for (final entry in copy.payload.entries)
          if (!_graphKeys.contains(entry.key)) entry.key: entry.value,
        for (final key in _graphKeys)
          if (place.payload.containsKey(key)) key: place.payload[key],
      },
    );

/// Walks up [parentOf] from [parentId] to the nearest id in [survivors],
/// returning null when the chain reaches the root or a dropped ancestor with
/// no surviving forebear. Cycle-guarded.
String? _nearestSurvivingAncestor(
  String? parentId,
  Map<String, String?> parentOf,
  Set<String> survivors,
) {
  var p = parentId;
  final seen = <String>{};
  while (p != null && !survivors.contains(p)) {
    if (!seen.add(p)) return null;
    p = parentOf[p];
  }
  return p;
}

/// Returns [message] with its `parentId` column AND `payload['parentId']`
/// set to [parentId] (rowsToBlob round-trips payload verbatim, so both must
/// agree). Identity-returns when unchanged. The payload map is copied (purity).
MessageRowData _withParent(MessageRowData message, String? parentId) {
  if (message.parentId == parentId) return message;
  final payload = <String, dynamic>{...message.payload, 'parentId': parentId};
  return MessageRowData(
    id: message.id,
    chatId: message.chatId,
    parentId: parentId,
    role: message.role,
    content: message.content,
    model: message.model,
    createdAt: message.createdAt,
    orderIndex: message.orderIndex,
    payload: payload,
  );
}

/// Returns [message] with `orderIndex` replaced by [orderIndex].
MessageRowData _withOrderIndex(MessageRowData message, int orderIndex) {
  return MessageRowData(
    id: message.id,
    chatId: message.chatId,
    parentId: message.parentId,
    role: message.role,
    content: message.content,
    model: message.model,
    createdAt: message.createdAt,
    orderIndex: orderIndex,
    payload: message.payload,
  );
}

/// Returns [message] with `payload['childrenIds']` rewritten to the derived
/// child id list among [all] (§7.4): those it lists in their order there, the
/// server's own in its copy, and then any others. The payload map is copied so
/// the input rows are never mutated (purity).
MessageRowData withDerivedChildren(
  MessageRowData message,
  List<MessageRowData> all,
) {
  final derived = ChatBlobMapper.deriveChildrenIds(message.id, all);
  final listed = message.payload['childrenIds'];
  final childrenIds = {
    if (listed is List) ...listed.whereType<String>().where(derived.contains),
    ...derived,
  }.toList();
  final payload = <String, dynamic>{
    ...message.payload,
    'childrenIds': childrenIds,
  };
  return MessageRowData(
    id: message.id,
    chatId: message.chatId,
    parentId: message.parentId,
    role: message.role,
    content: message.content,
    model: message.model,
    createdAt: message.createdAt,
    orderIndex: message.orderIndex,
    payload: payload,
  );
}

/// Deepest leaf reachable by walking children from the root, used only as a
/// last-resort currentId when neither side's choice survived. Walks the active
/// branch by always taking the last (newest) child; falls back to any survivor
/// when no root exists.
String? _deepestLeaf(List<MessageRowData> messages) {
  if (messages.isEmpty) return null;
  final byId = {for (final m in messages) m.id: m};

  // Find a starting node: the first root (parentId null or absent in the set),
  // falling back to any survivor when no root exists.
  MessageRowData? start;
  for (final m in messages) {
    if (m.parentId == null || !byId.containsKey(m.parentId)) {
      start = m;
      break;
    }
  }
  start ??= messages.first;

  var current = start;
  final seen = <String>{};
  while (true) {
    if (!seen.add(current.id)) return current.id;
    final children = ChatBlobMapper.deriveChildrenIds(current.id, messages);
    if (children.isEmpty) return current.id;
    final next = byId[children.last];
    if (next == null) return current.id;
    current = next;
  }
}

/// The fields of a message its text is in.
const kMessageTextFields = {'content', 'output'};

/// [local] with the text of the [server]'s copy, unless that has none: one
/// deleted elsewhere and made anew by a save without its text gets it back
/// from here.
MessageRowData _withServerText(MessageRowData local, MessageRowData? server) {
  if (server == null ||
      server.content.isEmpty && (storedOutput(server.payload)?.isEmpty ?? true)) {
    return local;
  }
  return MessageRowData(
    id: local.id,
    chatId: local.chatId,
    parentId: local.parentId,
    role: local.role,
    content: server.content,
    model: local.model,
    createdAt: local.createdAt,
    orderIndex: local.orderIndex,
    payload: <String, dynamic>{
      for (final MapEntry(:key, :value) in local.payload.entries)
        if (!kMessageTextFields.contains(key)) key: value,
      for (final field in kMessageTextFields)
        if (server.payload.containsKey(field)) field: server.payload[field],
    },
  );
}

/// [local] with [server]'s `contextSummary` when [local] has none: Open
/// WebUI writes a compaction's summary onto a message, and a push of a copy
/// without it would drop it on the server.
MessageRowData _withServerSummary(
  MessageRowData local,
  MessageRowData? server,
) {
  const key = 'contextSummary';
  final summary = server?.payload[key];
  if (summary is! String || summary.isEmpty || local.payload[key] is String) {
    return local;
  }
  return MessageRowData(
    id: local.id,
    chatId: local.chatId,
    parentId: local.parentId,
    role: local.role,
    content: local.content,
    model: local.model,
    createdAt: local.createdAt,
    orderIndex: local.orderIndex,
    payload: <String, dynamic>{...local.payload, key: summary},
  );
}
