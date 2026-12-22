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
typedef CompletionTried = ({bool queued, bool listed});

/// `tried` in a request-completion op's payload says whether its request may
/// have reached the server: false on a new op, a map once one is about to be
/// made ([OutboxCompletionTries.noteCompletionTry]).
CompletionTried? _triedOf(OutboxOp op, Map<String, dynamic> payload) =>
    switch (payload['tried']) {
      final Map tried => (
        queued: tried['queued'] == true,
        listed: tried['listed'] == true,
      ),
      false => null,
      // From before this was kept, or kept in full: what failed may have been
      // sent, and how is not known.
      final tried =>
        tried == true || op.attempts > 0
            ? (queued: false, listed: false)
            : null,
    };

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
      await _setTried(op, payload, {
        'queued': payload['queue'] == true || (before?.queued ?? false),
        'listed': listed && (before?.listed ?? true),
      });
    }
  });

  /// The person sends the failed request [seq] again: what an earlier one came
  /// to no longer holds it back. One that only waits keeps what is known.
  Future<void> forgetFailedTry(int seq) => transaction(() async {
    final op = await opBySeq(seq);
    if (op == null ||
        op.status != OutboxStatus.failed ||
        op.kind != OutboxKind.requestCompletion.name) {
      return;
    }
    final payload = jsonDecode(op.payload);
    if (payload is Map<String, dynamic>) await _setTried(op, payload, false);
  });

  Future<void> _setTried(
    OutboxOp op,
    Map<String, dynamic> payload,
    Object tried,
  ) => (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
    OutboxOpsCompanion(
      payload: Value(jsonEncode({...payload, 'tried': tried})),
    ),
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
