import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';

/// What a chat's creation sent: its messages, by the ids made on this device,
/// each with the hash of what it said ([sentMessageHash]). [after] is the
/// newest date of the server's that a pull had seen then: the chat it made is
/// no older, by the server's own clock.
typedef SentCreation = ({Map<String, String> messages, int after});

/// `sent` in a createChat op's payload, written just before its request and
/// kept until the chat has the server's id, whatever changes here meanwhile.
SentCreation? sentCreationOf(OutboxOp op) => switch (sentIn(op)) {
  {'messages': final Map messages, 'after': final int after} => (
    messages: {
      for (final MapEntry(:key, :value) in messages.entries) '$key': '$value',
    },
    after: after,
  ),
  _ => null,
};

/// What a note's creation sent: a hash of its title and one of its text.
/// [after] is [SentCreation]'s, in the notes' nanoseconds.
typedef SentNote = ({String title, String data, int after});

SentNote? sentNoteOf(OutboxOp op) => switch (sentIn(op)) {
  {
    'title': final String title,
    'data': final String data,
    'after': final int after,
  } =>
    (title: title, data: data, after: after),
  _ => null,
};

/// What [op]'s payload says was sent, null when it says nothing.
Object? sentIn(OutboxOp op) {
  try {
    return switch (jsonDecode(op.payload)) {
      {'sent': final Object? sent} => sent,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}

/// Whether the request of createChat op [op] may have reached the server: it
/// failed, or the app was closed in it. An op of an earlier version says only
/// the first.
bool creationWasTried(OutboxOp op) =>
    op.attempts > 0 || sentCreationOf(op) != null;

extension OutboxSentCreations on OutboxDao {
  Future<void> noteCreationSent(int seq, SentCreation sent) =>
      _noteSent(seq, {'messages': sent.messages, 'after': sent.after});

  Future<void> noteNoteSent(int seq, SentNote sent) => _noteSent(seq, {
    'title': sent.title,
    'data': sent.data,
    'after': sent.after,
  });

  Future<void> _noteSent(int seq, Object sent) =>
      (update(outboxOps)..where((t) => t.seq.equals(seq))).write(
        OutboxOpsCompanion(payload: Value(jsonEncode({'sent': sent}))),
      );

  /// The creations of [kind] waiting for a try.
  Future<List<OutboxOp>> waitingCreations([
    OutboxKind kind = OutboxKind.createChat,
  ]) =>
      (select(outboxOps)
            ..where(
              (t) =>
                  t.kind.equals(kind.name) &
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
