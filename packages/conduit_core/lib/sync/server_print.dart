import 'dart:convert';

import 'package:conduit_core/database/app_database.dart' show MessageRow;
import 'package:conduit_core/database/mappers/device_text.dart';
import 'package:conduit_core/models/answer_failure.dart'
    show withoutAnswerFailures;
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kSettledHereMetadataKey,
        kStoppedHereMetadataKey,
        kTakenFromServerMetadataKey;
import 'package:conduit_core/services/worker_manager.dart' show WorkerManager;
import 'package:conduit_core/models/chat_message.dart'
    show kCompletionViaTetherKey, kTetherRelayErrorKey;
import 'package:conduit_core/sync/id_remapper.dart' show sentMessageHash;

/// What [message], the JSON of one, says to the server: without what this
/// device keeps for itself.
Map<String, dynamic> asSent(Map<String, dynamic> message) {
  final sent = Map<String, dynamic>.from(
    withoutDeviceText(withoutAnswerFailures(message))! as Map,
  );
  final metadata = sent['metadata'];
  if (metadata is Map && metadata.keys.any(_ownMarks.contains)) {
    final rest = {
      for (final MapEntry(:key, :value) in metadata.entries)
        if (!_ownMarks.contains(key)) '$key': value,
    };
    rest.isEmpty ? sent.remove('metadata') : sent['metadata'] = rest;
  }
  if (sent['error'] case final Map error
      when error.containsKey(kTetherRelayErrorKey)) {
    sent['error'] = {...error}..remove(kTetherRelayErrorKey);
  }
  return sent;
}

/// What this device notes in a message's metadata: of its own saves, and of a
/// request to one of the user's devices, which a pull puts back
/// (`withStoredTetherRecord`).
const _ownMarks = {
  kCompletionViaTetherKey,
  kSettledHereMetadataKey,
  kStoppedHereMetadataKey,
  kTakenFromServerMetadataKey,
};

/// Tells one copy of a message from another ([Messages.serverPrint]): by what
/// it says to the server, and what it follows. Its replies are not in it: the
/// server lists them itself. Nor is who wrote it, which the server adds to each
/// message it is sent, so that one saved here and the server's copy are the
/// same.
String messagePrint(Map<String, dynamic> message, String? parentId) {
  final sent = asSent(message)
    ..remove('user')
    ..remove('user_id');
  return '${sentMessageHash(sent)} ${parentId ?? ''}';
}

/// A stored message as a worker takes it: its text is shared, not copied.
typedef StoredMessage = ({String id, String payload, String? parentId});

typedef MessagePrintsOffload = Future<Map<String, String>> Function(
  List<StoredMessage> messages,
);

/// [storedMessagePrints] on the worker [manager] gives when it is needed.
MessagePrintsOffload messagePrintsOn(WorkerManager Function() manager) =>
    (messages) => manager().schedule(
      storedMessagePrints,
      messages,
      debugLabel: 'push.messagePrints',
    );

StoredMessage storedMessage(MessageRow row) =>
    (id: row.id, payload: row.payload, parentId: row.parentId);

/// The [messagePrint] of each of [messages], by id. None for one whose JSON
/// can't be read. For a worker.
Map<String, String> storedMessagePrints(List<StoredMessage> messages) {
  final prints = <String, String>{};
  for (final (:id, :payload, :parentId) in messages) {
    try {
      if (jsonDecode(payload) case final Map<String, dynamic> message) {
        prints[id] = messagePrint(message, parentId);
      }
    } on FormatException {
      continue;
    }
  }
  return prints;
}
