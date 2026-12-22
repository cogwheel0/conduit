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

extension OutboxCompletionTries on OutboxDao {
  /// Notes that the request for answer [assistantMessageId] of chat [chatId]
  /// is about to be made, and returns whether it was before: the server may
  /// have it then. Kept on the op, as a try the app did not outlive counts no
  /// attempt.
  Future<bool> noteCompletionTry(String chatId, String assistantMessageId) =>
      transaction(() async {
        final ops =
            await (select(outboxOps)..where(
                  (t) =>
                      t.chatId.equals(chatId) &
                      t.kind.equals(OutboxKind.requestCompletion.name),
                ))
                .get();
        var before = false;
        for (final op in ops) {
          final payload = jsonDecode(op.payload);
          if (payload is! Map<String, dynamic> ||
              payload['assistantMessageId'] != assistantMessageId) {
            continue;
          }
          before = payload['tried'] == true || op.attempts > 0;
          if (payload['tried'] == true) continue;
          await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
            OutboxOpsCompanion(
              payload: Value(jsonEncode({...payload, 'tried': true})),
            ),
          );
        }
        return before;
      });
}
