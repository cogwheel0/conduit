import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';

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

/// Whether answer [row] says it has ended, or null when it does not say. One
/// whose request was refused here before it went has not.
bool? answerEnded(MessageRow row) => switch (jsonDecode(row.payload)) {
  {'metadata': {'completionRefused': true}} => false,
  {'done': final bool done} => done,
  _ => null,
};

/// Requests that failed here, though the server took one of their tries.
extension OutboxLandedAnswers on OutboxDao {
  /// The failed requests of chat [chatId] with an answer still to come.
  Future<List<int>> failedUnanswered(String chatId) async => [
    for (final op
        in await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name) &
                  t.status.equals(OutboxStatus.failed),
            ))
            .get())
      if (!await _answered(chatId, op)) op.seq,
  ];

  /// Ends those of [failed] whose answers a pull of chat [chatId] has brought
  /// since: there is nothing left to retry or cancel, or to hold up what waits
  /// behind them.
  Future<void> settleAnswered(String chatId, List<int> failed) async {
    for (final seq in failed) {
      final op = await opBySeq(seq);
      if (op != null && await _answered(chatId, op)) await markDone(seq);
    }
  }

  /// Whether all its answers have ended. A server that marks none has given
  /// one with words.
  Future<bool> _answered(String chatId, OutboxOp op) async {
    final ids = requestCompletionAnswerIds(op.payload);
    for (final id in ids) {
      final row = await attachedDatabase.messagesDao.getMessage(chatId, id);
      if (row == null) return false;
      if (!(answerEnded(row) ?? row.content.trim().isNotEmpty)) return false;
    }
    return ids.isNotEmpty;
  }
}

extension OutboxCompletionTries on OutboxDao {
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
  Future<void> noteCompletionTry(
    String chatId,
    String assistantMessageId, {
    required bool listed,
  }) => transaction(() async {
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

  /// The answers of the request for [answerId] in chat [chatId], when the
  /// server may have it.
  Future<Set<String>> triedAnswers(String chatId, String answerId) async {
    for (final (op, payload) in await _completionOps(chatId)) {
      final ids = requestCompletionAnswerIds(op.payload);
      if (ids.contains(answerId) && _triedOf(op, payload) != null) return ids;
    }
    return const {};
  }

  /// Has the server drop the answers [cancelled] requests may have begun there
  /// and that are gone here: a save that leaves them out does not, and the next
  /// pull would bring them back.
  Future<void> deleteTriedAnswers(
    String chatId,
    Iterable<OutboxOp> cancelled,
  ) async {
    final ids = <String>[];
    for (final op in cancelled) {
      final payload = jsonDecode(op.payload);
      if (payload is! Map<String, dynamic> || _triedOf(op, payload) == null) {
        continue;
      }
      for (final id in requestCompletionAnswerIds(op.payload)) {
        if (await attachedDatabase.messagesDao.getMessage(chatId, id) == null) {
          ids.add(id);
        }
      }
    }
    if (ids.isEmpty) return;
    await enqueue(
      kind: OutboxKind.deleteMessages,
      chatId: chatId,
      payload: {kDeleteMessagesIdsKey: ids},
    );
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
