import 'package:conduit_core/models/chat_message.dart';

/// Returns a trimmed message id, or `null` when the value is blank.
String? normalizeMessageId(Object? value) {
  final id = value?.toString().trim();
  if (id == null || id.isEmpty) {
    return null;
  }
  return id;
}

/// Coerces OpenWebUI-style id lists into normalized message ids.
List<String> coerceMessageIdList(Object? value) {
  if (value is! Iterable) {
    return const <String>[];
  }

  return value.map(normalizeMessageId).nonNulls.toList(growable: false);
}

/// Builds a lookup of normalized child ids grouped by parent id.
Map<String, List<String>> buildChildrenByParent<T>(
  Iterable<T> messages, {
  required String? Function(T message) idOf,
  required String? Function(T message) parentIdOf,
}) {
  final childrenByParent = <String, List<String>>{};
  for (final message in messages) {
    final id = idOf(message);
    final parentId = parentIdOf(message);
    if (id == null || parentId == null) {
      continue;
    }
    childrenByParent.putIfAbsent(parentId, () => <String>[]).add(id);
  }
  return childrenByParent;
}

/// Collects a message id and all descendants using an existing child lookup.
Set<String> collectDescendantIds(
  String messageId,
  Map<String, List<String>> childrenByParent,
) {
  final rootId = normalizeMessageId(messageId);
  if (rootId == null) {
    return const <String>{};
  }

  final result = <String>{};
  final pending = <String>[rootId];
  while (pending.isNotEmpty) {
    final id = pending.removeLast();
    if (result.add(id)) {
      pending.addAll(childrenByParent[id] ?? const <String>[]);
    }
  }
  return result;
}

/// Walks from [currentId] to the root by following parent ids.
List<T> chainToRoot<T>(
  String currentId, {
  required Map<String, T> messagesById,
  required String? Function(T message) parentIdOf,
}) {
  final chain = <T>[];
  final visited = <String>{};
  var nextId = normalizeMessageId(currentId);

  while (nextId != null && visited.add(nextId)) {
    final message = messagesById[nextId];
    if (message == null) {
      break;
    }
    chain.add(message);
    nextId = parentIdOf(message);
  }

  return chain.reversed.toList(growable: false);
}

/// Resolves the leaf Open WebUI would show after selecting [messageId].
///
/// Mirrors the web client's `getDeepestChildId`: from [messageId], repeatedly
/// follow the LAST id in `childrenIds` (list order, never timestamps) until a
/// message has no children. A child that was already visited ends the walk, so
/// a malformed cycle terminates.
///
/// Unlike the web client, a child id that has no message is skipped rather than
/// returned: the result is persisted as the chat's current message, so it must
/// always name a message that exists. [messagesById] is never modified. Returns
/// null when [messageId] itself is blank or unknown.
String? deepestLastChildId<T>(
  String messageId, {
  required Map<String, T> messagesById,
  required Iterable<String> Function(T message) childrenIdsOf,
}) {
  final startId = normalizeMessageId(messageId);
  if (startId == null || !messagesById.containsKey(startId)) {
    return null;
  }

  var currentId = startId;
  final visited = <String>{startId};
  while (true) {
    final children = childrenIdsOf(
      messagesById[currentId] as T,
    ).where(messagesById.containsKey);
    if (children.isEmpty) {
      return currentId;
    }
    final nextId = children.last;
    if (!visited.add(nextId)) {
      return currentId;
    }
    currentId = nextId;
  }
}

/// Lists the ids sharing [messageId]'s parent, in the order Open WebUI shows
/// them, [messageId] included.
///
/// A parented message uses the parent's `childrenIds` order (ids with no
/// message are skipped), followed by any child that points at the parent but is
/// not listed. A root message uses every root message in [messagesById] order,
/// like the web client. Returns an empty list when [messageId] is unknown.
List<String> orderedSiblingIds<T>(
  String messageId, {
  required Map<String, T> messagesById,
  required String? Function(T message) parentIdOf,
  required Iterable<String> Function(T message) childrenIdsOf,
}) {
  final id = normalizeMessageId(messageId);
  final message = id == null ? null : messagesById[id];
  if (id == null || message == null) {
    return const <String>[];
  }

  final parentId = parentIdOf(message);
  final ordered = <String>[];
  final seen = <String>{};
  void add(String candidate) {
    if (messagesById.containsKey(candidate) && seen.add(candidate)) {
      ordered.add(candidate);
    }
  }

  final parent = parentId == null ? null : messagesById[parentId];
  if (parent != null) {
    childrenIdsOf(parent).forEach(add);
  }
  for (final entry in messagesById.entries) {
    if (parentIdOf(entry.value) == parentId) {
      add(entry.key);
    }
  }
  return ordered;
}

/// Finds same-role sibling messages for an item in a message tree.
List<T> sameRoleSiblings<T>({
  required String messageId,
  required T message,
  required Map<String, T> messagesById,
  required String? Function(T message) parentIdOf,
  required Iterable<String> Function(T message) childrenIdsOf,
  required String? Function(T message) roleOf,
}) {
  final id = normalizeMessageId(messageId);
  final parentId = parentIdOf(message);
  final role = roleOf(message);
  if (id == null || parentId == null || role == null) {
    return <T>[];
  }

  final parent = messagesById[parentId];
  if (parent == null) {
    return <T>[];
  }

  final siblings = <T>[];
  for (final siblingId in childrenIdsOf(parent)) {
    if (siblingId == id) {
      continue;
    }
    final sibling = messagesById[siblingId];
    if (sibling != null && roleOf(sibling) == role) {
      siblings.add(sibling);
    }
  }
  return siblings;
}

/// Returns the newest remaining message id using OpenWebUI timestamps.
String? latestRemainingMessageId<T>(
  Map<String, T> messagesById, {
  required num? Function(T message) timestampOf,
}) {
  String? latestId;
  num? latestTimestamp;
  String? fallbackId;

  for (final entry in messagesById.entries) {
    final timestamp = timestampOf(entry.value);
    if (timestamp == null) {
      fallbackId = entry.key;
      continue;
    }
    if (latestTimestamp == null || timestamp >= latestTimestamp) {
      latestId = entry.key;
      latestTimestamp = timestamp;
    }
  }

  return latestId ?? fallbackId;
}

/// Reads a `ChatMessage` parent id from metadata.
String? chatMessageParentId(ChatMessage message) =>
    normalizeMessageId(message.metadata?['parentId']);

/// Reads `ChatMessage` child ids from metadata.
List<String> chatMessageChildrenIds(ChatMessage message) =>
    coerceMessageIdList(message.metadata?['childrenIds']);

/// Builds a lookup of chat messages by id.
Map<String, ChatMessage> chatMessagesById(Iterable<ChatMessage> messages) {
  return <String, ChatMessage>{
    for (final message in messages) ?normalizeMessageId(message.id): message,
  };
}

/// Builds a parent-to-children lookup for chat messages.
Map<String, List<String>> chatMessageChildrenByParent(
  Iterable<ChatMessage> messages,
) {
  return buildChildrenByParent<ChatMessage>(
    messages,
    idOf: (message) => normalizeMessageId(message.id),
    parentIdOf: chatMessageParentId,
  );
}

/// Collects a chat message id and descendants using `ChatMessage` metadata.
Set<String> chatMessageDescendantIds(
  Iterable<ChatMessage> messages,
  String messageId,
) {
  return collectDescendantIds(messageId, chatMessageChildrenByParent(messages));
}

/// Computed OpenWebUI deletion plan for one message tree representation.
class OpenWebUiDeletePlan {
  const OpenWebUiDeletePlan({
    required this.rootId,
    required this.deletedIds,
    required this.movedIds,
    required this.deletedParentId,
  });

  final String rootId;
  final Set<String> deletedIds;

  /// What follows [deletedParentId] from now on.
  final List<String> movedIds;
  final String? deletedParentId;
}

class OpenWebUiRawDeleteResult {
  const OpenWebUiRawDeleteResult({
    required this.deletedIds,
    required this.currentId,
  });

  final Set<String> deletedIds;
  final String? currentId;
}

/// Builds the delete plan shared by typed and raw adapters.
///
/// A question goes with its answers, an answer with its tools' rows. What
/// followed them follows the deleted message's parent. Open WebUI's own delete
/// also takes the next question along with an answer: `deleteKeepingReplies`
/// keeps it there.
///
/// A child counts whether its parent lists it or not: a message sent from this
/// device can be missing from that list until the chat is read again.
OpenWebUiDeletePlan? buildOpenWebUiDeletePlan<T>(
  Map<String, T> messagesById,
  String messageId, {
  required String? Function(T message) parentIdOf,
  required Iterable<String> Function(T message) childrenIdsOf,
  required String? Function(T message) roleOf,
}) {
  final rootId = normalizeMessageId(messageId);
  if (rootId == null) {
    return null;
  }
  final message = messagesById[rootId];
  if (message == null) {
    return null;
  }

  Iterable<String> childrenOf(String id) => {
    for (final child in childrenIdsOf(messagesById[id] as T))
      if (messagesById.containsKey(child)) child,
    for (final MapEntry(:key, :value) in messagesById.entries)
      if (parentIdOf(value) == id) key,
  };
  final isQuestion = roleOf(message) == 'user';
  final deletedIds = {rootId};
  final movedIds = <String>[];
  void follow(String id) {
    for (final childId in childrenOf(id)) {
      final role = roleOf(messagesById[childId] as T);
      if (role == 'tool' ||
          isQuestion && role == 'assistant' && id == rootId) {
        if (deletedIds.add(childId)) follow(childId);
      } else {
        movedIds.add(childId);
      }
    }
  }

  follow(rootId);

  return OpenWebUiDeletePlan(
    rootId: rootId,
    deletedParentId: parentIdOf(message),
    deletedIds: deletedIds,
    movedIds: movedIds,
  );
}

/// [buildOpenWebUiDeletePlan] for raw history messages.
OpenWebUiDeletePlan? rawDeletePlan(
  Map<String, Map<String, dynamic>> messagesById,
  String messageId,
) => buildOpenWebUiDeletePlan(
  messagesById,
  messageId,
  parentIdOf: rawMessageParentId,
  childrenIdsOf: rawMessageChildrenIds,
  roleOf: rawMessageRole,
);

/// The ids that deleting [messageId] removes ([buildOpenWebUiDeletePlan]).
Set<String> openWebUiDeletedMessageIds(
  Iterable<ChatMessage> messages,
  String messageId,
) {
  final messagesById = chatMessagesById(messages);
  final plan = buildOpenWebUiDeletePlan<ChatMessage>(
    messagesById,
    messageId,
    parentIdOf: chatMessageParentId,
    childrenIdsOf: chatMessageChildrenIds,
    roleOf: (message) => message.role,
  );
  return plan?.deletedIds ?? const <String>{};
}

/// Applies OpenWebUI 0.10 message deletion semantics to local chat messages.
List<ChatMessage> deleteOpenWebUiMessageFromChatMessages(
  Iterable<ChatMessage> messages,
  String messageId,
) {
  final rootId = normalizeMessageId(messageId);
  if (rootId == null) {
    return messages.toList(growable: false);
  }

  final original = messages.toList(growable: false);
  final messagesById = chatMessagesById(original);
  final plan = buildOpenWebUiDeletePlan<ChatMessage>(
    messagesById,
    rootId,
    parentIdOf: chatMessageParentId,
    childrenIdsOf: chatMessageChildrenIds,
    roleOf: (message) => message.role,
  );
  if (plan == null) {
    return original;
  }

  return [
    for (final candidate in original)
      if (!plan.deletedIds.contains(candidate.id))
        _reparentAfterOpenWebUiDelete(
          candidate,
          deletedMessageId: plan.rootId,
          deletedParentId: plan.deletedParentId,
          movedIds: plan.movedIds,
        ),
  ];
}

/// [messages] without [gone] and nothing else, linked as [parents] says: the
/// new parent of each message in it. What else followed one of [gone] follows
/// the last message kept before it.
List<ChatMessage> chatMessagesWithout(
  List<ChatMessage> messages,
  Set<String> gone, {
  Map<String, String?> parents = const {},
}) {
  final byId = chatMessagesById(messages);
  String? parentOf(ChatMessage message) => parents.containsKey(message.id)
      ? parents[message.id]
      : chatMessageParentId(message);
  String? keptBefore(String? id) {
    final seen = <String>{};
    while (id != null && gone.contains(id) && seen.add(id)) {
      final message = byId[id];
      id = message == null ? null : parentOf(message);
    }
    return gone.contains(id) ? null : id;
  }

  final moved = {
    for (final message in messages)
      if (!gone.contains(message.id))
        if (keptBefore(parentOf(message)) case final parent
            when parent != chatMessageParentId(message))
          message.id: parent,
  };
  if (gone.isEmpty && moved.isEmpty) return messages;
  return [
    for (final message in messages)
      if (!gone.contains(message.id))
        if (moved.containsKey(message.id) ||
            moved.containsValue(message.id) ||
            chatMessageChildrenIds(message)
                .any((id) => gone.contains(id) || moved.containsKey(id)))
          message.copyWith(
            metadata: {
              for (final MapEntry(:key, :value)
                  in (message.metadata ?? const <String, dynamic>{}).entries)
                if (key != 'parentId' || !moved.containsKey(message.id))
                  key: value,
              'parentId': ?moved[message.id],
              'childrenIds': {
                for (final id in chatMessageChildrenIds(message))
                  if (!gone.contains(id) &&
                      (!moved.containsKey(id) || moved[id] == message.id))
                    id,
                for (final MapEntry(:key, :value) in moved.entries)
                  if (value == message.id) key,
              }.toList(),
            },
          )
        else
          message,
  ];
}

/// Applies OpenWebUI deletion semantics to a mutable raw history message map.
///
/// The input map is updated in place. Values are expected to be cloned by the
/// caller when preserving the original payload matters.
Set<String>? deleteOpenWebUiMessageFromRawMessages(
  Map<String, Map<String, dynamic>> messagesById,
  String messageId,
) {
  final plan = rawDeletePlan(messagesById, messageId);
  if (plan == null) {
    return null;
  }

  messagesById.removeWhere((id, _) => plan.deletedIds.contains(id));

  for (final entry in messagesById.entries) {
    final id = entry.key;
    final message = entry.value;
    final children = rawMessageChildrenIds(message)
        .where((id) => !plan.deletedIds.contains(id))
        .toList(growable: true);
    if (plan.deletedParentId != null && id == plan.deletedParentId) {
      for (final movedId in plan.movedIds) {
        if (!children.contains(movedId)) {
          children.add(movedId);
        }
      }
    }
    message['childrenIds'] = children;

    if (plan.movedIds.contains(id)) {
      if (plan.deletedParentId == null) {
        message.remove('parentId');
      } else {
        message['parentId'] = plan.deletedParentId;
      }
    }
  }

  return plan.deletedIds;
}

/// Returns OpenWebUI's replacement current id after applying [plan].
///
/// OpenWebUI starts at the deleted message's parent, then repeatedly follows
/// the last child until it reaches a leaf. For root deletes, it starts from the
/// last remaining root message.
String? currentIdAfterOpenWebUiDelete<T>(
  Map<String, T> messagesById,
  OpenWebUiDeletePlan plan, {
  required String? Function(T message) parentIdOf,
  required Iterable<String> Function(T message) childrenIdsOf,
}) {
  String? currentId = plan.deletedParentId;
  Iterable<String> childIds;
  if (currentId == null) {
    childIds = [
      for (final entry in messagesById.entries)
        if (parentIdOf(entry.value) == null) entry.key,
    ];
  } else {
    final current = messagesById[currentId];
    childIds = current == null ? const <String>[] : childrenIdsOf(current);
  }

  final visited = <String>{?currentId};
  while (childIds.isNotEmpty) {
    final nextId = childIds.last;
    if (!visited.add(nextId)) {
      break;
    }
    currentId = nextId;
    final current = messagesById[currentId];
    childIds = current == null ? const <String>[] : childrenIdsOf(current);
  }

  return currentId != null && messagesById.containsKey(currentId)
      ? currentId
      : null;
}

/// Applies OpenWebUI deletion semantics to raw history messages and returns
/// both deleted ids and the replacement OpenWebUI current id.
OpenWebUiRawDeleteResult? deleteOpenWebUiMessageFromRawHistory(
  Map<String, Map<String, dynamic>> messagesById,
  String messageId,
) {
  final plan = rawDeletePlan(messagesById, messageId);
  if (plan == null) {
    return null;
  }

  deleteOpenWebUiMessageFromRawMessages(messagesById, messageId);
  return OpenWebUiRawDeleteResult(
    deletedIds: plan.deletedIds,
    currentId: currentIdAfterOpenWebUiDelete<Map<String, dynamic>>(
      messagesById,
      plan,
      parentIdOf: rawMessageParentId,
      childrenIdsOf: rawMessageChildrenIds,
    ),
  );
}

ChatMessage _reparentAfterOpenWebUiDelete(
  ChatMessage message, {
  required String deletedMessageId,
  required String? deletedParentId,
  required List<String> movedIds,
}) {
  final metadata = Map<String, dynamic>.from(
    message.metadata ?? const <String, dynamic>{},
  );
  var changed = false;

  if (deletedParentId != null && message.id == deletedParentId) {
    metadata['childrenIds'] = [
      ...chatMessageChildrenIds(message).where((id) => id != deletedMessageId),
      ...movedIds,
    ];
    changed = true;
  }

  if (movedIds.contains(message.id)) {
    if (deletedParentId == null) {
      changed = metadata.remove('parentId') != null || changed;
    } else if (metadata['parentId'] != deletedParentId) {
      metadata['parentId'] = deletedParentId;
      changed = true;
    }
  }

  return changed ? message.copyWith(metadata: metadata) : message;
}

/// Resolves the user parent for an assistant, falling back to earlier users.
String? assistantParentUserMessageId({
  required List<ChatMessage> messages,
  required int assistantIndex,
}) {
  if (assistantIndex < 0 || assistantIndex >= messages.length) {
    return null;
  }

  final parentId = chatMessageParentId(messages[assistantIndex]);
  if (parentId != null) {
    return parentId;
  }

  for (var index = assistantIndex - 1; index >= 0; index--) {
    final message = messages[index];
    if (message.role == 'user') {
      return message.id;
    }
  }
  return null;
}

/// Coerces OpenWebUI history messages into a normalized map.
Map<String, Map<String, dynamic>> coerceRawMessageMap(Object? value) {
  if (value is! Map) {
    return const <String, Map<String, dynamic>>{};
  }

  final messages = <String, Map<String, dynamic>>{};
  value.forEach((key, rawMessage) {
    final id = normalizeMessageId(key);
    if (id == null || rawMessage is! Map) {
      return;
    }
    messages[id] = coerceRawJsonMap(rawMessage)..['id'] = id;
  });
  return messages;
}

/// Coerces a raw JSON-like map into a `Map<String, dynamic>`.
Map<String, dynamic> coerceRawJsonMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  if (value is Map) {
    final result = <String, dynamic>{};
    value.forEach((key, item) {
      result[key.toString()] = item;
    });
    return result;
  }
  return <String, dynamic>{};
}

/// Reads an OpenWebUI parent id from a raw history message.
String? rawMessageParentId(Map<String, dynamic> message) =>
    normalizeMessageId(message['parentId']);

/// Reads OpenWebUI child ids from a raw history message.
List<String> rawMessageChildrenIds(Map<String, dynamic> message) =>
    coerceMessageIdList(message['childrenIds']);

/// The message an Open WebUI history shows ([currentId] when it names a
/// message with a role), as its web client recovers a missing one
/// (`sanitizeHistory`): the newest message nothing answers, else the first.
/// Null for a history with no message.
String? openWebUiShownMessageId(
  Map<String, Map<String, dynamic>> messagesById,
  String? currentId,
) {
  if (rawMessageRole(messagesById[currentId] ?? const {}) != null) {
    return currentId;
  }
  String? newest;
  num newestAt = -1;
  for (final MapEntry(key: id, value: message) in messagesById.entries) {
    if (rawMessageChildrenIds(message).isNotEmpty) continue;
    final at = message['timestamp'] is num ? message['timestamp'] as num : 0;
    if (at > newestAt) {
      newest = id;
      newestAt = at;
    }
  }
  return newest ?? messagesById.keys.firstOrNull;
}

/// Reads an OpenWebUI role from a raw history message.
String? rawMessageRole(Map<String, dynamic> message) =>
    normalizeMessageId(message['role']);
