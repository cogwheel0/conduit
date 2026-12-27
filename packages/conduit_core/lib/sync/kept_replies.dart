import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/message_tree_utils.dart';

/// [deleteKeepingReplies] of chat [chatId] with the app's own requests, all as
/// one session. [delete] makes the delete of one message.
Future<void> deleteKeepingRepliesWith(
  ApiService api,
  String chatId,
  List<String> ids, {
  required Future<void> Function(String id) delete,
  ApiAuthSnapshot? authSnapshot,
}) => deleteKeepingReplies(
  ids,
  read: () => api.getChatRaw(chatId, authSnapshot: authSnapshot),
  write: (chat) => api.updateChatRaw(chatId, chat, authSnapshot: authSnapshot),
  delete: delete,
  keepsMessages: () => api.keepsMessagesLeftOut(authSnapshot: authSnapshot),
  mergesFields: () => api.mergesMessageFields(authSnapshot: authSnapshot),
);

/// Deletes the messages [ids] of a chat on the server one by one, with a
/// question's answers and an answer's tool rows, and nothing else that follows
/// them. Open WebUI deletes the direct replies to a message with it, the next
/// question after an answer too: what is to stay is hung on the last message
/// kept before it first.
///
/// Goes by the chat as [read] now, never by this device's copy, and sends only
/// the messages that move, as they were read. It reads again until nothing is
/// left to move, and throws while something is: nothing is deleted then. A
/// message that another device hangs there between the last read and the delete
/// still goes; Open WebUI has no way to rule that out.
///
/// Where [keepsMessages] says no, the server replaces a history and has no
/// delete of one message: [delete] writes the chat without it then, and keeps
/// its replies itself. A move before that would only be one more write that
/// another device's change can be lost in.
Future<void> deleteKeepingReplies(
  List<String> ids, {
  required Future<Map<String, dynamic>?> Function() read,
  required Future<Object?> Function(Map<String, dynamic> chat) write,
  required Future<void> Function(String id) delete,
  required Future<bool?> Function() keepsMessages,
  required Future<bool> Function() mergesFields,
}) async {
  var sent = const <String, Map<String, dynamic>>{};
  var alone = false;
  for (var attempt = 0; ; attempt++) {
    final (:history, :messages, :end) = _historyOf(await read());
    if (alone) {
      for (final MapEntry(key: id, value: before) in sent.entries) {
        if (_madeAnew(messages, id, before)) {
          await delete(id);
          messages.remove(id);
        }
      }
    }
    final (:moved, :left) = _plan(messages, ids);
    if (moved.isEmpty) {
      for (final id in [...ids, ...left]) {
        await delete(id);
      }
      if (end != null) {
        await _reopen(end, messages, ids, read, write, keepsMessages);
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
    final keeps = alone ? true : await keepsMessages();
    if (keeps == false) {
      for (final id in ids) {
        await delete(id);
      }
      return;
    }
    // One that doesn't tell may replace the history: it is sent all of it.
    final all = keeps == null;
    await write({
      'history': {
        if (all) ...history,
        'messages': {
          for (final MapEntry(key: id, value: message) in messages.entries)
            if (all || moved.containsKey(id))
              id: {
                for (final MapEntry(:key, :value) in message.entries)
                  if (!alone || !_keptByServer.contains(key)) key: value,
                if (moved.containsKey(id)) 'parentId': moved[id],
                if (all) 'childrenIds': _repliesOnceMoved(id, message, moved),
              },
        },
      },
    });
  }
}

/// What replies to [message], with [id], once the messages [moved] have their
/// new parents. Open WebUI makes these lists anew from 0.10.0 on.
List<String> _repliesOnceMoved(
  String id,
  Map<String, dynamic> message,
  Map<String, String?> moved,
) => {
  for (final reply in rawMessageChildrenIds(message))
    if (!moved.containsKey(reply)) reply,
  for (final MapEntry(key: reply, value: parent) in moved.entries)
    if (parent == id) reply,
}.toList();

/// What a server that merges fields keeps of a message when it isn't sent: all
/// that has a column of its own, by either of its names (`ChatMessage` in Open
/// WebUI's models/chat_messages.py). Its role goes along all the same, as the
/// server passes over a message without one. So does what has no column: it is
/// replaced as one.
const _keptByServer = {
  'user_id',
  'childrenIds',
  'content',
  'output',
  'model',
  'model_id',
  'files',
  'sources',
  'embeds',
  'meta',
  'done',
  'status_history',
  'statusHistory',
  'error',
  'usage',
  'context_summary',
  'contextSummary',
  'created_at',
  'timestamp',
};

/// Whether message [id] of [messages], sent as it was [before] but for its
/// place, had been deleted by then, and was made anew by that. Such a row holds
/// nothing the server would have kept, and has another time: the server gives it
/// that of the move, as none was sent, and leaves the one of a row it has. Where
/// that can't be told the message stays, and so does one that something follows:
/// a delete would take that along.
bool _madeAnew(
  Map<String, Map<String, dynamic>> messages,
  String id,
  Map<String, dynamic> before,
) {
  final now = messages[id];
  if (now == null) return false;
  int? second(Object? time) =>
      time is num ? (time > 10000000000 ? time / 1000 : time).floor() : null;
  final (was, made) = (second(before['timestamp']), second(now['timestamp']));
  // The server has no time for one it can't read: then it is 0.
  return was != null &&
      made != null &&
      made != 0 &&
      made != was &&
      now.entries.every(
        (entry) =>
            const {'timestamp', 'user_id', 'childrenIds'}.contains(entry.key) ||
            !_keptByServer.contains(entry.key) ||
            entry.value == null ||
            entry.value == '',
      ) &&
      !messages.values.any((other) => rawMessageParentId(other) == id);
}

/// Opens the branch that ended in [end] again, if deleting [ids] from
/// [messages] had the server go on to its last one. The delete is done by then:
/// a failure here is none of it, and the chat only shows the other branch.
Future<void> _reopen(
  String end,
  Map<String, Map<String, dynamic>> messages,
  List<String> ids,
  Future<Map<String, dynamic>?> Function() read,
  Future<Object?> Function(Map<String, dynamic> chat) write,
  Future<bool?> Function() keepsMessages,
) async {
  final gone = _goneWith(messages, ids);
  if (gone.isEmpty || gone.contains(end)) return;
  try {
    final after = _historyOf(await read());
    if (after.end == end ||
        !after.messages.containsKey(end) ||
        // Someone went on from there: the server knows its end better.
        after.messages.values.any(
          (other) => rawMessageParentId(other) == end,
        ) ||
        await keepsMessages() != true) {
      return;
    }
    await write({
      'history': {'currentId': end},
    });
  } catch (error, stackTrace) {
    DebugLogger.error(
      'open-branch-not-put-back',
      scope: 'sync/messages',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

({
  Map<String, dynamic> history,
  Map<String, Map<String, dynamic>> messages,
  String? end,
})
_historyOf(Map<String, dynamic>? raw) {
  final history = switch (raw) {
    {'chat': {'history': final Map<dynamic, dynamic> history}} =>
      Map<String, dynamic>.from(history),
    _ => const <String, dynamic>{},
  };
  return (
    history: history,
    messages: {
      if (history['messages'] case final Map<dynamic, dynamic> messages)
        for (final MapEntry(:key, :value) in messages.entries)
          if (value is Map) '$key': Map<String, dynamic>.from(value),
    },
    end: normalizeMessageId(history['currentId']),
  );
}

/// What deleting [ids] from [messages] is to remove.
Set<String> _goneWith(
  Map<String, Map<String, dynamic>> messages,
  List<String> ids,
) => {for (final id in ids) ...?rawDeletePlan(messages, id)?.deletedIds};

/// What the server would do deleting [ids] from [messages] one by one. The new
/// parents of what would go and is to stay, and of all else that follows: empty
/// when nothing would. And what is [left] that is to go as well.
({Map<String, String?> moved, List<String> left}) _plan(
  Map<String, Map<String, dynamic>> messages,
  List<String> ids,
) {
  final gone = _goneWith(messages, ids);
  final parents = {
    for (final MapEntry(:key, :value) in messages.entries)
      key: rawMessageParentId(value),
  };
  // A list of replies that tells otherwise is what the server goes by.
  final listed = {
    for (final id in gone) id: rawMessageChildrenIds(messages[id]!),
  };

  final left = {...parents};
  final others = <String>[];
  var takesMore = false;
  void delete(String id) {
    if (!left.containsKey(id)) return;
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

  ids.forEach(delete);
  for (final id in gone) {
    if (!left.containsKey(id)) continue;
    others.add(id);
    delete(id);
  }
  if (!takesMore) return (moved: const {}, left: others);

  String? keptBefore(String? id) {
    final seen = <String>{};
    while (id != null && gone.contains(id) && seen.add(id)) {
      id = parents[id];
    }
    return id == null || gone.contains(id) ? null : id;
  }

  return (
    moved: {
      for (final MapEntry(:key, value: parent) in parents.entries)
        if (!gone.contains(key) &&
            (gone.contains(parent) ||
                listed.values.any((replies) => replies.contains(key))))
          key: keptBefore(parent),
    },
    left: others,
  );
}
