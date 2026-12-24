/// How Open WebUI 0.14.3 keeps a chat's messages: one row each, apart from the
/// chat (`models/chats.py`, `models/chat_messages.py`).
///
/// Not ported: the clean-up of a message's `usage` and `output`.
library;

typedef FakeMessages = Map<String, Map<String, dynamic>>;

/// The keys of a message the server keeps in columns of their own. An update
/// that leaves one out keeps it; any other key goes when it is left out.
const _columns = {
  'role',
  'parentId',
  'content',
  'output',
  'model',
  'files',
  'sources',
  'embeds',
  'meta',
  'done',
  'statusHistory',
  'error',
  'usage',
  'contextSummary',
};

FakeMessages _messagesIn(Object? history) {
  final messages = history is Map ? history['messages'] : null;
  return {
    if (messages is Map)
      for (final MapEntry(:key, :value) in messages.entries)
        if (value is Map) '$key': Map<String, dynamic>.from(value),
  };
}

/// `_history_messages`: the messages [chat] was sent with. A legacy list
/// becomes a chain.
FakeMessages sentMessages(Map<String, dynamic> chat) {
  final history = chat['history'];
  final listed = chat['messages'];
  if ((history is Map && history['messages'] is Map) || listed is! List) {
    return _messagesIn(history);
  }
  final messages = <String, Map<String, dynamic>>{};
  String? parentId;
  for (final (index, message) in listed.indexed) {
    if (message is! Map) continue;
    final sentId = message['id'];
    final id = sentId == null || sentId == '' ? '$index' : '$sentId';
    messages[id] = {
      ...Map<String, dynamic>.from(message),
      'id': id,
      'parentId': message['parentId'] ?? parentId,
    };
    parentId = id;
  }
  return messages;
}

/// `set_message_authors`: every message a client sends is its user's (since
/// 0.12.4).
void setAuthors(Map<String, dynamic> chat, String userId) {
  final history = chat['history'];
  final messages = history is Map ? history['messages'] : null;
  for (final message in [
    if (messages is Map) ...messages.values,
    if (chat['messages'] case final List listed) ...listed,
  ]) {
    if (message is! Map) continue;
    message['user_id'] = userId;
    if (message['role'] == 'user') message['user'] = _author(userId);
  }
}

/// `shared_chat_response`: names who wrote each question in [chat], [owner]
/// when nobody is.
void nameAuthors(Map<String, dynamic> chat, String owner) {
  final history = chat['history'];
  final messages = history is Map ? history['messages'] : null;
  for (final message in [
    if (messages is Map) ...messages.values,
    if (chat['messages'] case final List listed) ...listed,
  ]) {
    if (message is! Map || message['role'] != 'user') continue;
    final author = message['user_id'] = authorOf(message, owner);
    final user = message['user'];
    if (user is! Map || user['id'] != author || user['name'] is! String) {
      message['user'] = _author(author);
    }
  }
}

/// Who wrote [message]: a blank id is none.
String authorOf(Map<dynamic, dynamic> message, String owner) {
  final user = message['user'];
  return [
    message['user_id'],
    if (user is Map) user['id'],
  ].whereType<String>().firstWhere((id) => id.isNotEmpty, orElse: () => owner);
}

Map<String, dynamic> _author(String id) => {'id': id, 'name': 'Name of $id'};

/// `get_current_message_id`.
String? sentCurrentId(Map<String, dynamic> chat) {
  final history = chat['history'];
  for (final id in [
    if (history is Map) history['currentId'],
    chat['currentId'],
    chat['branchPointMessageId'],
    if (chat['messages'] case final List listed)
      for (final message in listed.reversed)
        if (message is Map) message['id'],
  ]) {
    if (id is String && id.isNotEmpty) return id;
  }
  return null;
}

/// `merge_history`: the messages of both, [incoming]'s copy where both have
/// one, with each message's `childrenIds` made anew from the parents.
Map<String, dynamic> mergeHistory(
  Map<String, dynamic> existing,
  Map<String, dynamic> incoming,
) {
  final merged = <String, Map<String, dynamic>>{
    for (final MapEntry(:key, :value) in {
      ..._messagesIn(existing),
      ..._messagesIn(incoming),
    }.entries)
      key: {...value, 'childrenIds': <String>[]},
  };
  for (final MapEntry(:key, :value) in merged.entries) {
    (merged[value['parentId']]?['childrenIds'] as List<String>?)?.add(key);
  }
  return {
    ...existing,
    ...incoming,
    'messages': merged,
    'currentId': [
      incoming['currentId'],
      existing['currentId'],
    ].where(merged.containsKey).firstOrNull,
  };
}

/// `_repair_chat_current_id`: each message is listed by its parent, and the
/// chat ends at the last reply below its current message, or at the newest
/// message without a reply when it has no usable one.
void repairCurrentId(Map<String, dynamic> history) {
  final messages = history['messages'];
  if (messages is! Map) return;
  List<Object?> below(Object? id) =>
      (messages[id] as Map?)?['childrenIds'] as List? ?? const [];
  for (final MapEntry(:key, :value) in messages.entries.toList()) {
    final parent = messages[(value as Map)['parentId']];
    if (parent is! Map) continue;
    final children = parent['childrenIds'];
    if (children is! List) {
      parent['childrenIds'] = <Object?>[key];
    } else if (!children.contains(key)) {
      parent['childrenIds'] = [...children, key];
    }
  }
  bool named(Object? value) => value is String && value.isNotEmpty;
  bool isEnd(Map<dynamic, dynamic> message) =>
      named(message['id']) && named(message['role']);

  final currentId = history['currentId'];
  final current = messages[currentId];
  final output = current is Map ? current['output'] : null;
  final outputRole = output is List
      ? output
            .whereType<Map<dynamic, dynamic>>()
            .map((item) => item['role'])
            .where(named)
            .firstOrNull
      : null;
  final timestamp = current is Map ? current['timestamp'] : null;
  final strayAnswer =
      current is Map &&
      outputRole == 'assistant' &&
      current['parentId'] == null &&
      (timestamp == null || timestamp == 0) &&
      messages.length > 1;
  if (current is Map && isEnd(current) && !strayAnswer) {
    Object? end = currentId;
    final seen = <Object?>{};
    while (seen.add(end)) {
      final next = below(end).reversed.where((id) {
        final child = messages[id];
        if (seen.contains(id) || child is! Map) return false;
        final meta = child['meta'];
        // A queued message waits in the queue, not on the branch shown.
        final queued =
            meta is Map &&
            meta['status'] == 'pending' &&
            meta['internal'] != true;
        return child['id'] == id &&
            isEnd(child) &&
            child['parentId'] == end &&
            !queued;
      }).firstOrNull;
      if (next == null) break;
      end = next;
    }
    history['currentId'] = end;
    return;
  }

  Object? latest;
  num latestTime = -1;
  for (final MapEntry(:key, :value) in messages.entries) {
    if (value is! Map || !named(value['role']) || below(key).isNotEmpty) {
      continue;
    }
    final time = value['timestamp'];
    final at = time is num ? time : 0;
    if (at > latestTime) (latest, latestTime) = (key, at);
  }
  if (latest != null) history['currentId'] = latest;
}

/// When a row was made, in seconds. The server takes only times since 2020;
/// here a test's small clock counts too.
num _createdAt(Map<String, dynamic> row) {
  final time = row['timestamp'];
  if (time is! num) return 0;
  return time > 10000000000 ? time ~/ 1000 : time;
}

/// `upsert_message`: [message], as sent, into [rows]. What a stored one keeps
/// is in [_columns]; it keeps its time too.
void upsertRow(
  FakeMessages rows,
  String id,
  Map<String, dynamic> message, {
  required int now,
  required String owner,
}) {
  final stored = rows[id];
  if (stored != null) {
    final time = stored['timestamp'];
    rows[id] = {
      for (final MapEntry(:key, :value) in stored.entries)
        if (_columns.contains(key)) key: value,
      ...message,
      'id': id,
      'user_id': stored['user_id'],
      // One in milliseconds is kept as it was sent only while it is sent.
      if (time is int &&
          (time <= 10000000000 || !message.containsKey('timestamp')))
        'timestamp': _createdAt(stored),
    };
    return;
  }
  final row = {
    ...message,
    'id': id,
    'user_id': authorOf(message, owner),
    if (!message.containsKey('content')) 'content': '',
    if (!message.containsKey('timestamp')) 'timestamp': now,
  };
  // Versions of the first message have no parent to order them.
  if (row['parentId'] == null && row['timestamp'] is int) {
    for (final other in rows.values) {
      if (other['parentId'] == null && _createdAt(row) <= _createdAt(other)) {
        row['timestamp'] = _createdAt(other).toInt() + 1;
      }
    }
  }
  rows[id] = row;
}

/// `_messages_map`: [rows] as a chat's history holds them, in the order they
/// were made.
FakeMessages readRows(FakeMessages rows) {
  final ids = rows.keys.toList()
    ..sort((a, b) {
      final byTime = _createdAt(rows[a]!).compareTo(_createdAt(rows[b]!));
      return byTime != 0 ? byTime : a.compareTo(b);
    });
  final messages = <String, Map<String, dynamic>>{
    for (final id in ids)
      id: {
        ...rows[id]!,
        'childrenIds': <Object?>[
          if (rows[id]!['childrenIds'] case final List children)
            for (final child in children)
              if (child is String &&
                  (!rows.containsKey(child) || rows[child]!['parentId'] == id))
                child,
        ],
      },
  };
  for (final MapEntry(:key, :value) in messages.entries) {
    final children = messages[value['parentId']]?['childrenIds'] as List?;
    if (children != null && !children.contains(key)) children.add(key);
  }
  final place = <Object?, int>{
    for (final message in messages.values)
      for (final (index, child) in (message['childrenIds'] as List).indexed)
        child: index,
  };
  // Those made in the same second keep the order their parent lists them in.
  final order = {for (final (index, id) in ids.indexed) id: index};
  ids.sort((a, b) {
    final byTime = _createdAt(rows[a]!).compareTo(_createdAt(rows[b]!));
    if (byTime != 0) return byTime;
    final byPlace = (place[a] ?? 0).compareTo(place[b] ?? 0);
    return byPlace != 0 ? byPlace : order[a]!.compareTo(order[b]!);
  });
  return {for (final id in ids) id: messages[id]!};
}
