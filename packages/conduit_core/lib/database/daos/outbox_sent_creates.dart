import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';

/// What a chat's creation sent: the ids of its messages, made on this device,
/// and when. The chat here may change afterwards; this does not.
typedef SentCreation = ({Set<String> messageIds, int at});

/// `sent` in a createChat op's payload, written just before its request.
SentCreation? sentCreationOf(OutboxOp op) {
  final Object? payload;
  try {
    payload = jsonDecode(op.payload);
  } on FormatException {
    return null;
  }
  return switch (payload) {
    {'sent': {'messages': final List ids, 'at': final int at}} => (
      messageIds: ids.whereType<String>().toSet(),
      at: at,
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
                'messages': [...sent.messageIds],
                'at': sent.at,
              },
            }),
          ),
        ),
      );
}
