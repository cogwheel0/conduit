import 'message_tree_utils.dart'
    show
        buildChildrenByParent,
        coerceMessageIdList,
        collectDescendantIds,
        deepestLastChildId;

/// Puts back what an earlier version of the app saved in a loop: a question
/// hung on an answer that comes after it, so that the turns before it are out
/// of reach. Every copy of a chat is read through here, and the stored ones were
/// once (`AppDatabase.migration`).
///
/// Changes nothing but a question in a loop, and there only where it is the one
/// question that follows an answer newer than itself, and where it can be told
/// which branch it was asked in. Null where there is none.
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
    final asked = _timeOf(byId[id]!)!;
    // What was there as the question was asked, and what may have been.
    bool older(String other) => (_timeOf(byId[other]!) ?? asked) < asked;
    final below = collectDescendantIds(
      id,
      buildChildrenByParent(
        byId.keys,
        idOf: (other) => other,
        parentIdOf: (other) => _parentOf(now(other)),
      ),
    );
    final others = [
      for (final other in byId.keys)
        if (!below.contains(other) && (_timeOf(byId[other]!) ?? asked) <= asked)
          other,
    ];
    final followed = {
      for (final other in byId.keys)
        if (!loop.contains(other) && older(other)) _parentOf(now(other)),
    };
    final ends = [
      for (final other in others)
        if (byId[other]!['role'] == 'assistant' && !followed.contains(other))
          other,
    ];
    String? before;
    for (final end in ends) {
      if (before == null || _timeOf(byId[end]!)! >= _timeOf(byId[before]!)!) {
        before = end;
      }
    }
    // Under none of them though something was there, maybe under one of the same
    // second, or under one of two branches that nothing tells apart: better left
    // than put into the wrong one. With nothing there it was the first.
    if (before == null && others.isNotEmpty ||
        !others.every(older) ||
        ends.any((end) => _branches(byId, from(before!).way, from(end).way))) {
      continue;
    }
    endsInLoop |= loop.contains(currentId);
    // Of several answers to one question, the one the chat shows.
    if (before != null &&
        ends.contains(currentId) &&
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

/// Whether the ways up from two messages part at a question: an edited one has
/// its own branch beside it.
bool _branches(
  Map<String, Map<String, dynamic>> byId,
  Set<String> way,
  Set<String> other,
) {
  bool isQuestion(Set<String> own, Set<String> others) =>
      byId[own.where((id) => !others.contains(id)).lastOrNull]?['role'] ==
      'user';
  return isQuestion(way, other) || isQuestion(other, way);
}

bool _isMisplaced(Map<String, Map<String, dynamic>> byId, String id) {
  final message = byId[id]!;
  if (message['role'] != 'user') return false;
  final parent = byId[_parentOf(message)];
  if (parent?['role'] != 'assistant') return false;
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
