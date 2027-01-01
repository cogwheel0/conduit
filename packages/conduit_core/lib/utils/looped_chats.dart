import 'message_tree_utils.dart' show coerceMessageIdList, deepestLastChildId;

/// Puts back what an earlier version of the app saved in a loop: a question
/// hung on an answer that comes after it, so that the turns before it are out
/// of reach. Every copy of a chat is read through here, and the stored ones were
/// once (`AppDatabase.migration`).
///
/// Changes nothing but a question in a loop, and there only where it is the one
/// question with a parent newer than itself. Null where there is none.
///
/// [messages] are a history's, by id. Gives those to change as they are to be:
/// each such question, and the messages it is listed under; and the message the
/// chat shows last. Of a chat that ended in the loop, Open WebUI names the
/// message before the end as that: the last reply below it is.
({Map<String, Map<String, dynamic>> messages, String? currentId})?
questionsPutBack(Map<String, dynamic> messages, String? currentId) {
  final byId = <String, Map<String, dynamic>>{
    for (final MapEntry(:key, :value) in messages.entries)
      if (value is Map<String, dynamic>) key: value,
  };
  final changed = <String, Map<String, dynamic>>{};
  var endsInLoop = false;
  Map<String, dynamic> now(String id) => changed[id] ?? byId[id]!;
  // From [id] up, and whether that leads back to it.
  ({Set<String> way, bool loops}) from(String id) {
    final way = <String>{};
    String? at = id;
    while (at != null && byId.containsKey(at) && way.add(at)) {
      at = _parentOf(now(at));
    }
    return (way: way, loops: at == id);
  }

  for (final id
      in byId.keys.where((id) => _isMisplaced(byId, id)).toList()
        ..sort((a, b) => _timeOf(byId[a]!)!.compareTo(_timeOf(byId[b]!)!))) {
    final (way: loop, :loops) = from(id);
    final wrong = _parentOf(byId[id]!)!;
    if (!loops || loop.where((other) => _isMisplaced(byId, other)).length > 1) {
      continue;
    }
    final followed = {for (final key in byId.keys) _parentOf(now(key))};
    endsInLoop |= loop.contains(currentId);
    final asked = _timeOf(byId[id]!)!;
    String? before;
    final others = <String>[];
    for (final MapEntry(key: other, value: message) in byId.entries) {
      final at = _timeOf(message);
      if (message['role'] != 'assistant' ||
          at == null ||
          at >= asked ||
          followed.contains(other) ||
          from(other).way.contains(id)) {
        continue;
      }
      others.add(other);
      if (before == null || at >= _timeOf(byId[before]!)!) before = other;
    }
    // Of several answers to one question, the one the chat shows.
    if (before != null &&
        others.contains(currentId) &&
        _parentOf(now(currentId!)) == _parentOf(now(before))) {
      before = currentId;
    }
    changed[id] = {...now(id), 'parentId': before};
    if (now(wrong)['childrenIds'] case final List<dynamic> children) {
      changed[wrong] = {
        ...now(wrong),
        'childrenIds': [
          for (final child in children)
            if (child != id) child,
        ],
      };
    }
    if (before != null) {
      final children = now(before)['childrenIds'];
      changed[before] = {
        ...now(before),
        'childrenIds': [
          if (children is List)
            for (final child in children)
              if (child != id) child,
          id,
        ],
      };
    }
  }
  if (changed.isEmpty) return null;
  return (
    messages: changed,
    currentId: endsInLoop
        ? deepestLastChildId(
            currentId!,
            messagesById: {...byId, ...changed},
            childrenIdsOf: (message) =>
                coerceMessageIdList(message['childrenIds']),
          )
        : currentId,
  );
}

/// [history], a chat's, with its questions put back ([questionsPutBack]).
/// Itself where nothing is out of place.
Map<String, dynamic> historyPutBack(Map<String, dynamic> history) {
  final messages = history['messages'];
  if (messages is! Map<String, dynamic>) return history;
  final currentId = history['currentId'];
  final putBack = questionsPutBack(
    messages,
    currentId is String ? currentId : null,
  );
  if (putBack == null) return history;
  return {
    ...history,
    'messages': {...messages, ...putBack.messages},
    'currentId': ?putBack.currentId,
  };
}

/// [response], a chat as the server returns it, with its questions put back.
Map<String, dynamic> chatResponsePutBack(Map<String, dynamic> response) {
  final chat = response['chat'];
  final history = chat is Map<String, dynamic> ? chat['history'] : null;
  if (history is! Map<String, dynamic>) return response;
  final putBack = historyPutBack(history);
  if (identical(putBack, history)) return response;
  return {
    ...response,
    'chat': {...chat as Map<String, dynamic>, 'history': putBack},
  };
}

bool _isMisplaced(Map<String, Map<String, dynamic>> byId, String id) {
  final message = byId[id]!;
  if (message['role'] != 'user') return false;
  final parent = byId[_parentOf(message)];
  final at = _timeOf(message);
  final parentAt = parent == null ? null : _timeOf(parent);
  return at != null && parentAt != null && parentAt > at;
}

String? _parentOf(Map<String, dynamic> message) =>
    switch (message['parentId']) {
      final String id => id,
      _ => null,
    };

num? _timeOf(Map<String, dynamic> message) => switch (message['timestamp']) {
  final num at => at,
  _ => null,
};
