import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';
import 'outbox_kept_deletes.dart';

/// Every answer a request-completion op's [rawPayload] asks for: its own
/// and, for a multi-model turn, each column's. Empty when unreadable.
Set<String> requestCompletionAnswerIds(String rawPayload) {
  final ids = <String>{};
  try {
    final decoded = jsonDecode(rawPayload);
    if (decoded is! Map) return ids;
    final primary = decoded['assistantMessageId'];
    if (primary is String && primary.isNotEmpty) ids.add(primary);
    final comparison = decoded.containsKey('comparison')
        ? ComparisonGroupSnapshot.fromJson(decoded['comparison'])
        : null;
    if (comparison != null) {
      for (final slot in comparison.slots) {
        ids.add(slot.assistantMessageId);
      }
    }
  } catch (_) {}
  return ids;
}

/// Payload key of a `deleteMessages` op for the answers a Cancel or a Stop took
/// back before anything was known to be written: the server may have written
/// one all the same, and then it stays.
const String kDeleteOnlyEmptyKey = 'onlyEmpty';

/// The kinds of op that, parked, hold up no op of [kind] behind them: a held
/// answer's delete, for a change of the chat an answer given up on, and for one
/// of a note a refused edit of it: each edit sends the note as it is then.
List<String> kindsLetPast(String kind) => [
  OutboxKind.deleteMessages.name,
  if (kind == OutboxKind.updateChat.name) OutboxKind.requestCompletion.name,
  if (kind == OutboxKind.noteUpdate.name || kind == OutboxKind.notePin.name)
    OutboxKind.noteUpdate.name,
];

/// The kinds of op that, still waiting, hold up no op of [kind] behind them. A
/// change of the chat can wait long, as for its folder to be made, and sends the
/// messages as they are here once it goes. One under way has read them already,
/// and does hold up their delete.
List<String> kindsWaitingLetPast(String kind) => [
  if (kind == OutboxKind.deleteMessages.name) OutboxKind.updateChat.name,
  // The chat goes, and all of that with it.
  if (kind == OutboxKind.deleteChat.name) ...[
    OutboxKind.updateChat.name,
    OutboxKind.requestCompletion.name,
    OutboxKind.deleteMessages.name,
  ],
];

/// Whether the server has accepted the request of a stored `requestCompletion`
/// op's [rawPayload]; with [unstopped], and no Stop has reached it since.
/// False when unreadable.
bool requestCompletionSubmitted(String rawPayload, {bool unstopped = false}) {
  try {
    final decoded = jsonDecode(rawPayload);
    return decoded is Map &&
        decoded['submitted'] == true &&
        !(unstopped && decoded['stopped'] == true);
  } catch (_) {
    return false;
  }
}

/// Whether a Stop reached the turn of a stored `requestCompletion` op's
/// [rawPayload]. False when unreadable.
bool requestCompletionStopped(String rawPayload) {
  try {
    final decoded = jsonDecode(rawPayload);
    return decoded is Map && decoded['stopped'] == true;
  } catch (_) {
    return false;
  }
}

/// What is known of a request made for an op that has no reply yet. [queued]:
/// one asked the server to hold its question. [listed]: each had a socket
/// session, without which the server runs the request and lists no task for it.
/// [retried]: it failed, and the person asked for it again since.
typedef CompletionTried = ({bool queued, bool listed, bool retried});

/// `tried` in a request-completion op's payload says whether its request may
/// have reached the server: false on a new op, a map once one is about to be
/// made ([OutboxCompletionTries.noteCompletionTry]).
CompletionTried? _triedOf(OutboxOp op, Map<String, dynamic> payload) =>
    switch (payload['tried']) {
      final Map tried => (
        queued: tried['queued'] == true,
        listed: tried['listed'] == true,
        retried: tried['retried'] == true,
      ),
      false => null,
      // From before this was kept, or kept in full: what failed may have been
      // sent, and how is not known.
      final tried =>
        tried == true || op.attempts > 0
            ? (queued: false, listed: false, retried: false)
            : null,
    };

/// Payload key of a request made before messages it is answered from were
/// deleted: their ids. Made again, it goes behind that delete.
const String _kAnsweredFromGone = 'answeredFromGone';

Set<String> _idsIn(OutboxOp op, String key) {
  try {
    if (jsonDecode(op.payload) case final Map<dynamic, dynamic> payload) {
      if (payload[key] case final List<dynamic> ids) {
        return {...ids.whereType<String>()};
      }
    }
  } on FormatException {
    // Unreadable: it names none.
  }
  return const {};
}

extension OutboxCompletionTries on OutboxDao {
  /// Whether a message of chat [chatId] still [waits] to be sent, one given up
  /// on included, and whether one is on its way or the server is [answering]
  /// it. A stopped one is neither.
  Future<({bool waits, bool answering})> answersOwed(String chatId) async {
    var waits = false, answering = false;
    for (final (op, payload) in await _completionOps(chatId)) {
      if (payload['stopped'] == true) continue;
      if (payload['submitted'] != true && op.status != OutboxStatus.inFlight) {
        waits = true;
      } else if (op.status != OutboxStatus.failed) {
        answering = true;
      }
    }
    return (waits: waits, answering: answering);
  }

  /// The request made for answer [assistantMessageId] of chat [chatId] that has
  /// no reply yet, or null when none was.
  Future<CompletionTried?> completionTried(
    String chatId,
    String assistantMessageId,
  ) async {
    for (final (op, payload) in await _completionOps(chatId)) {
      if (payload['assistantMessageId'] == assistantMessageId) {
        return _triedOf(op, payload);
      }
    }
    return null;
  }

  /// Notes on its op, as the request for answer [assistantMessageId] of chat
  /// [chatId] is about to be made, that it was: from then on the server may
  /// have it, even if the app does not outlive the try.
  ///
  /// False, and nothing noted, when it is not to be made: the answer itself is
  /// gone, as with its whole chat, or a delete of the chat or of the server's
  /// messages goes first. It stands behind one that took it back since it was taken up
  /// ([requeueCompletionsWithout]); one that was under way then goes behind it
  /// now, if a message it would be answered from is deleted.
  Future<bool> noteCompletionTry(
    String chatId,
    String assistantMessageId, {
    required bool listed,
  }) => transaction(() async {
    final messages = attachedDatabase.messagesDao;
    if (await messages.getMessage(chatId, assistantMessageId) == null ||
        await waitsForDelete(chatId)) {
      return false;
    }
    final waiting = await activeForChat(
      chatId,
      domainKind: OutboxKind.requestCompletion,
    );
    final at = waiting.indexWhere(
      (op) =>
          requestCompletionAnswerIds(op.payload).contains(assistantMessageId),
    );
    if (waiting
        .take(at < 0 ? waiting.length : at)
        .any((op) => op.kind == OutboxKind.deleteMessages.name)) {
      return false;
    }
    if (at >= 0) {
      final gone = _idsIn(waiting[at], _kAnsweredFromGone);
      bool deletes(OutboxOp op) => op.kind == OutboxKind.deleteMessages.name;
      final last = waiting.lastIndexWhere(
        (op) =>
            deletes(op) && _idsIn(op, kDeleteMessagesIdsKey).any(gone.contains),
      );
      if (last > at) {
        // The deletes before that one go first too: each names the children its
        // message had once those were through. The rest stays as it follows.
        for (final (index, op) in waiting.indexed.skip(at)) {
          if (index > last || !deletes(op)) await _waitAgain(op);
        }
        return false;
      }
    }
    for (final (op, payload) in await _completionOps(chatId)) {
      if (payload['assistantMessageId'] != assistantMessageId) continue;
      final before = _triedOf(op, payload);
      await _write(op, payload, {
        'tried': {
          'queued': payload['queue'] == true || (before?.queued ?? false),
          'listed': listed && (before?.listed ?? true),
        },
      });
    }
    return true;
  });

  /// Ends each request of chat [chatId] that was made and whose answers have
  /// all [finished] on the server and are stored so, as a pull finds them:
  /// there is nothing left to ask for, retry or cancel. One under way is ended
  /// too, and what comes of its try no longer matters. A held one is left to
  /// its settle. Returns whether there was one.
  Future<bool> settleAnswered(
    String chatId,
    Future<bool> Function(String answerId) finished,
  ) => transaction(() async {
    var settled = false;
    for (final (op, payload) in await _completionOps(chatId)) {
      final answers = requestCompletionAnswerIds(op.payload);
      if (payload['held'] == true ||
          _triedOf(op, payload) == null ||
          answers.isEmpty) {
        continue;
      }
      var all = true;
      for (final id in answers) {
        // Asked of each: it stores what it finds.
        if (!await finished(id)) all = false;
      }
      if (!all) continue;
      await markDone(op.seq);
      settled = true;
    }
    return settled;
  });

  /// The person asks for the failed request [seq] again: what a try came to is
  /// still looked for first, and where that cannot be told, the next request
  /// goes all the same, and uses this up. One that only waits is left to look.
  Future<void> noteRetryAsked(int seq) => transaction(() async {
    final op = await opBySeq(seq);
    if (op == null ||
        op.status != OutboxStatus.failed ||
        op.kind != OutboxKind.requestCompletion.name) {
      return;
    }
    if (jsonDecode(op.payload) case final Map<String, dynamic> payload) {
      if (_triedOf(op, payload) case final tried?) {
        await _write(op, payload, {
          'tried': {
            'queued': tried.queued,
            'listed': tried.listed,
            'retried': true,
          },
        });
      }
    }
  });

  /// The request made for answer [assistantMessageId] of chat [chatId] was
  /// looked for: the server has it when [taken], and else will not answer it,
  /// so that the next one is the first again. Leaves the answers as the look
  /// stored them.
  Future<void> noteTryFound(
    String chatId,
    String assistantMessageId, {
    required bool taken,
  }) => transaction(() async {
    for (final (op, payload) in await _completionOps(chatId)) {
      if (payload['assistantMessageId'] != assistantMessageId) continue;
      await _write(op, payload, taken ? {'submitted': true} : {'tried': false});
    }
  });

  /// [markDeferred] for a try the server is known not to have taken: the next
  /// is the first again, and asks for the queue as that one did.
  Future<void> deferNotTaken(int seq, String error, int at) =>
      transaction(() async {
        final op = await opBySeq(seq);
        if (op == null) return;
        await markDeferred(seq, error: error, nextAttemptAt: at);
        final payload = jsonDecode(op.payload) as Map<String, dynamic>;
        if (payload case {'tried': {'queued': final bool asked}}) {
          await _write(op, payload, {'tried': false, if (asked) 'queue': true});
        }
      });

  /// Marks the requests of chat [chatId] still to be made: the person has named
  /// the chat, and none of them asks the server for a title. In the rename's
  /// own transaction, and kept with the request over a restart.
  Future<void> nameCompletions(String chatId) => transaction(() async {
    for (final (op, payload) in await _completionOps(chatId)) {
      await _write(op, payload, const {'named': true});
    }
  });

  /// A new request's [payload] for chat [chatId], marked while a rename waits:
  /// that one marked the requests before it.
  Future<Map<String, dynamic>> marked(
    String chatId,
    Map<String, dynamic> payload,
  ) async => {
    ...payload,
    if ((await pendingChatEdits(chatId)).flags.contains('titleEdit'))
      'named': true,
  };

  /// Whether the request for [assistantMessageId] is marked ([nameCompletions]).
  Future<bool> completionNamed(
    String chatId,
    String assistantMessageId,
  ) async => (await _completionOps(chatId)).any(
    (request) =>
        request.$2['named'] == true &&
        requestCompletionAnswerIds(request.$1.payload)
            .contains(assistantMessageId),
  );

  /// Takes the [removed] answers out of the requests of chat [chatId], and
  /// puts what is left behind all that is queued for it now. The mark of one
  /// taken out ([nameCompletions]) goes to those left. One that may have
  /// reached the server keeps its place while it is under way, and notes which
  /// [removed] messages it is answered from, by the [parents] each message had;
  /// one only taken up waits again, and is not made ([noteCompletionTry]).
  Future<void> requeueCompletionsWithout(
    String chatId,
    Set<String> removed, {
    Map<String, String?> parents = const {},
  }) async {
    final asked = await _completionOps(chatId);
    final named = asked.any((request) => request.$2['named'] == true);
    for (final (op, before) in asked) {
      final payload = {
        ..._withoutAnswers(before, removed),
        if (named) 'named': true,
      };
      final underWay = op.status == OutboxStatus.inFlight;
      if (removed.containsAll(requestCompletionAnswerIds(op.payload))) {
        await markDone(op.seq);
      } else if (underWay && _triedOf(op, before) != null) {
        final from = <String>{..._idsIn(op, _kAnsweredFromGone)};
        for (final id in requestCompletionAnswerIds(op.payload)) {
          final seen = <String>{};
          for (var at = parents[id]; at != null && seen.add(at);) {
            if (removed.contains(at)) from.add(at);
            at = parents[at];
          }
        }
        await _write(op, payload, {
          if (from.isNotEmpty) _kAnsweredFromGone: [...from],
        });
      } else {
        await _waitAgain(op, payload: payload);
      }
    }
  }

  /// Puts [op] behind all that is queued, with [payload] in place of its own.
  /// One under way waits again.
  Future<void> _waitAgain(OutboxOp op, {Map<String, dynamic>? payload}) async {
    final underWay = op.status == OutboxStatus.inFlight;
    await markDone(op.seq);
    await into(outboxOps).insert(
      op
          .toCompanion(true)
          .copyWith(
            seq: const Value.absent(),
            payload: Value(payload == null ? op.payload : jsonEncode(payload)),
            status: Value(underWay ? OutboxStatus.pending : op.status),
          ),
    );
  }

  /// A request's [payload] for the answers left of its comparison without the
  /// [removed]: a comparison still, or an ordinary turn for the only one.
  static Map<String, dynamic> _withoutAnswers(
    Map<String, dynamic> payload,
    Set<String> removed,
  ) {
    if (payload['comparison'] == null) return payload;
    final group = ComparisonGroupSnapshot.fromJson(payload['comparison']);
    final left = [
      for (final slot in group.slots)
        if (!removed.contains(slot.assistantMessageId)) slot,
    ];
    if (!group.isUsable || left.isEmpty || left.length == group.slots.length) {
      return payload;
    }
    return {
      ...payload,
      'assistantMessageId': left.first.assistantMessageId,
      'model': left.first.model,
      'comparison': ComparisonGroupSnapshot(
        userMessageId: group.userMessageId,
        slots: left,
      ).toJson(),
    }..removeWhere((key, _) => key == 'comparison' && left.length == 1);
  }

  Future<void> _write(
    OutboxOp op,
    Map<String, dynamic> payload,
    Map<String, Object> change,
  ) => (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
    OutboxOpsCompanion(payload: Value(jsonEncode({...payload, ...change}))),
  );

  Future<List<(OutboxOp, Map<String, dynamic>)>> _completionOps(
    String chatId,
  ) async => [
    for (final op
        in await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get())
      if (jsonDecode(op.payload) case final Map<String, dynamic> payload)
        (op, payload),
  ];
}
