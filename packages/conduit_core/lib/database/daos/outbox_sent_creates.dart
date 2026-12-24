import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';

/// What a chat's creation sent: its title, and its messages, by the ids made
/// on this device, each with the hash of what it said ([sentMessageHash]).
/// [after] is the newest date of the server's that a pull had seen then: the
/// chat it made is no older, by the server's own clock.
typedef SentCreation = ({
  String? title,
  Map<String, String> messages,
  int after,
});

/// `sent` in a createChat op's payload, written just before its request and
/// kept until the chat has the server's id, whatever changes here meanwhile.
SentCreation? sentCreationOf(OutboxOp op) {
  final Object? payload;
  try {
    payload = jsonDecode(op.payload);
  } on FormatException {
    return null;
  }
  return switch (payload) {
    {
      'sent':
          {'messages': final Map messages, 'after': final int after} &&
          final Map sent,
    } =>
      (
        title: sent['title'] as String?,
        messages: {
          for (final MapEntry(:key, :value) in messages.entries)
            '$key': '$value',
        },
        after: after,
      ),
    _ => null,
  };
}

/// Whether the request of createChat op [op] may have reached the server: it
/// failed, or the app was closed in it. An op of an earlier version says only
/// the first.
bool creationWasTried(OutboxOp op) =>
    op.attempts > 0 || sentCreationOf(op) != null;

extension OutboxSentCreations on OutboxDao {
  Future<void> noteCreationSent(int seq, SentCreation sent) =>
      (update(outboxOps)..where((t) => t.seq.equals(seq))).write(
        OutboxOpsCompanion(
          payload: Value(
            jsonEncode({
              'sent': {
                'title': sent.title,
                'messages': sent.messages,
                'after': sent.after,
              },
            }),
          ),
        ),
      );

  /// The createChat ops waiting for a try.
  Future<List<OutboxOp>> waitingCreations() =>
      (select(outboxOps)
            ..where(
              (t) =>
                  t.kind.equals(OutboxKind.createChat.name) &
                  t.status.equals(OutboxStatus.pending),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
          .get();

  /// Takes waiting op [seq] from the drainer. False when it has it already.
  Future<bool> claimWaiting(int seq) async =>
      await (update(outboxOps)..where(
            (t) => t.seq.equals(seq) & t.status.equals(OutboxStatus.pending),
          ))
          .write(
            const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
          ) >
      0;
}
