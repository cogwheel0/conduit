import 'dart:convert';

import 'package:conduit_core/database/app_database.dart' show MessageRow;
import 'package:conduit_core/database/mappers/device_text.dart';
import 'package:conduit_core/models/answer_failure.dart'
    show withoutAnswerFailures;
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kEndUnknownMetadataKey,
        kSettledHereMetadataKey,
        kStoppedHereMetadataKey,
        kTakenFromServerMetadataKey,
        kWrittenHereMetadataKey;
import 'package:conduit_core/services/worker_manager.dart' show WorkerManager;
import 'package:conduit_core/models/chat_message.dart'
    show kCompletionViaTetherKey, kTetherRelayErrorKey;
import 'package:conduit_core/sync/chat_merger.dart' show kMessageTextFields;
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
  kEndUnknownMetadataKey,
  kSettledHereMetadataKey,
  kStoppedHereMetadataKey,
  kTakenFromServerMetadataKey,
  kWrittenHereMetadataKey,
};

/// Tells one copy of a message from another ([Messages.serverPrint]): by what
/// it says to the server, and what it follows. Its replies are not in it: the
/// server lists them itself. Nor is who wrote it, which the server adds to each
/// message it is sent, so that one saved here and the server's copy are the
/// same. What its text is alone stands on a line of its own ([printsText]): an
/// earlier version of the app noted none.
String messagePrint(Map<String, dynamic> message, String? parentId) {
  final sent = asSent(message)
    ..remove('user')
    ..remove('user_id');
  return '${sentMessageHash(sent)} ${parentId ?? ''}\n${_textPrint(sent)}';
}

String _textPrint(Map<String, dynamic> sent) => sentMessageHash({
  for (final field in kMessageTextFields) field: sent[field],
});

/// Whether prints [a] and [b] are of the same copy of a message, also where
/// one was noted without its text.
bool samePrint(String? a, String? b) =>
    a == b || a?.split('\n').first == b?.split('\n').first;

/// Whether [message] has the very text of the copy that [print] is of. False
/// where that isn't known.
bool printsText(String? print, Map<String, dynamic> message) =>
    print != null && _textIn(print) == _textPrint(asSent(message));

String? _textIn(String? print) => print?.split('\n').skip(1).firstOrNull;

/// What is known of the server's copy, read as [print], of a message with a
/// change still to be saved, of which [known] was known before. Its text only
/// where one was known already: that is forgotten as a save of another text goes
/// out, which can stay unheard and still arrive. Were the text then changed back
/// here, it would seem to be the server's, and stay behind.
String printBesideChange(String print, String? known) =>
    _textIn(known) == null ? print.split('\n').first : print;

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
