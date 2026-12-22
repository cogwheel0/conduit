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

/// What a request-completion op's [payload] keeps of a request made for it
/// that has no reply yet, or null when none was. [queued]: one asked the
/// server to hold its question. [listed]: each had a socket session, without
/// which the server runs the request and lists no task for it.
({bool queued, bool listed})? completionTried(Map<String, dynamic> payload) =>
    switch (payload['tried']) {
      final Map tried => (
        queued: tried['queued'] == true,
        listed: tried['listed'] == true,
      ),
      _ => null,
    };

extension OutboxCompletionTries on OutboxDao {
  /// Notes on its op, as the request for answer [assistantMessageId] of chat
  /// [chatId] is about to be made, that it was ([completionTried]): from then
  /// on the server may have it, even if the app does not outlive the try.
  Future<void> noteCompletionTry(
    String chatId,
    String assistantMessageId, {
    required bool listed,
  }) => transaction(() async {
    final ops =
        await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get();
    for (final op in ops) {
      final payload = jsonDecode(op.payload);
      if (payload is! Map<String, dynamic> ||
          payload['assistantMessageId'] != assistantMessageId) {
        continue;
      }
      final before = completionTried(payload);
      final tried = {
        'queued': payload['queue'] == true || (before?.queued ?? false),
        'listed': listed && (before?.listed ?? true),
      };
      await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
        OutboxOpsCompanion(
          payload: Value(jsonEncode({...payload, 'tried': tried})),
        ),
      );
    }
  });
}
