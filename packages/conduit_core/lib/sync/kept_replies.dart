import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/utils/message_tree_utils.dart';

/// Deletes the messages [ids] of a chat on the server one by one, and nothing
/// that follows them but a deleted question's answers. Open WebUI deletes the
/// direct replies to a message with it, the next question after an answer too:
/// what is to stay is hung on the last message kept before it first.
///
/// Goes by the chat as [read] now, never by this device's copy, and sends only
/// the messages that move, as they were read. It reads again until nothing is
/// left to move, and throws while something is: nothing is deleted then. A
/// message that another device hangs there between the last read and the delete
/// still goes; Open WebUI has no way to rule that out.
Future<void> deleteKeepingReplies(
  List<String> ids, {
  required Future<Map<String, dynamic>?> Function() read,
  required Future<Object?> Function(Map<String, dynamic> chat) write,
  required Future<void> Function(List<String> ids) delete,
  required Future<bool> Function() keepsLeftOut,
  required Future<bool> Function() mergesFields,
}) async {
  var sent = const <String, Map<String, dynamic>>{};
  var alone = false;
  for (var attempt = 0; ; attempt++) {
    final (:messages, :end) = _historyOf(await read());
    if (alone) {
      // Deleted while it was moved, and made anew by that, without its text.
      for (final MapEntry(key: id, value: before) in sent.entries) {
        final now = messages[id];
        if (now != null && _hasText(before) && !_hasText(now)) {
          await delete([id]);
          messages.remove(id);
        }
      }
    }
    final moved = _toMove(messages, ids);
    if (moved.isEmpty) {
      await delete(ids);
      if (sent.isEmpty || end == null) return;
      // The server goes on to its last branch, which need not be the one that
      // was open.
      final after = _historyOf(await read());
      if (after.end != end &&
          after.messages.containsKey(end) &&
          await keepsLeftOut()) {
        await write({
          'history': {'currentId': end},
        });
      }
      return;
    }
    if (attempt == 3) {
      // An answer still running, or another person's message, stays where the
      // server has it.
      throw const SyncTerminalException(
        statusCode: 409,
        message: 'a reply to a deleted message stays on it',
        mayRecover: true,
      );
    }
    sent = {for (final id in moved.keys) id: messages[id]!};
    alone = await mergesFields();
    // A server that would lose what is left out is sent all of it.
    final all = !alone && !await keepsLeftOut();
    await write({
      'history': {
        'messages': {
          for (final MapEntry(key: id, value: message) in messages.entries)
            if (all || moved.containsKey(id))
              id: {
                for (final MapEntry(:key, :value) in message.entries)
                  if (!alone || !_keptByServer.contains(key)) key: value,
                if (moved.containsKey(id)) 'parentId': moved[id],
              },
        },
      },
    });
  }
}

/// What a server that merges fields keeps of a message when it isn't sent. The
/// rest has to go along: it replaces as one what has no column of its own.
const _keptByServer = {'childrenIds', 'content', 'output', 'model'};

bool _hasText(Map<String, dynamic> message) =>
    '${message['content'] ?? ''}'.isNotEmpty;

({Map<String, Map<String, dynamic>> messages, String? end}) _historyOf(
  Map<String, dynamic>? raw,
) {
  final history = switch (raw) {
    {'chat': {'history': final Map<dynamic, dynamic> history}} => history,
    _ => const <dynamic, dynamic>{},
  };
  return (
    messages: {
      if (history['messages'] case final Map<dynamic, dynamic> messages)
        for (final MapEntry(:key, :value) in messages.entries)
          if (value is Map) '$key': Map<String, dynamic>.from(value),
    },
    end: normalizeMessageId(history['currentId']),
  );
}

/// The new parents of what deleting [ids] from [messages] one by one would
/// take beside them, or all that follows them when it takes something; empty
/// when it takes nothing that is to stay.
Map<String, String?> _toMove(
  Map<String, Map<String, dynamic>> messages,
  List<String> ids,
) {
  final gone = {
    for (final id in ids) ...?rawDeletePlan(messages, id)?.deletedIds,
  };
  final parents = {
    for (final MapEntry(:key, :value) in messages.entries)
      key: rawMessageParentId(value),
  };
  // A list of replies that tells otherwise is what the server goes by.
  final listed = {
    for (final id in gone) id: rawMessageChildrenIds(messages[id]!),
  };

  final left = {...parents};
  var takesMore = false;
  for (final id in ids) {
    if (!left.containsKey(id)) continue;
    final taken = {
      for (final MapEntry(:key, value: parent) in left.entries)
        if (parent == id || (listed[id]?.contains(key) ?? false)) key,
    };
    if (!gone.containsAll(taken)) takesMore = true;
    final above = left[id];
    left
      ..removeWhere((key, _) => key == id || taken.contains(key))
      ..updateAll((_, parent) => taken.contains(parent) ? above : parent);
  }
  if (!takesMore) return const {};

  String? keptBefore(String? id) {
    final seen = <String>{};
    while (id != null && gone.contains(id) && seen.add(id)) {
      id = parents[id];
    }
    return id == null || gone.contains(id) ? null : id;
  }

  return {
    for (final MapEntry(:key, value: parent) in parents.entries)
      if (!gone.contains(key) &&
          (gone.contains(parent) ||
              listed.values.any((replies) => replies.contains(key))))
        key: keptBefore(parent),
  };
}
