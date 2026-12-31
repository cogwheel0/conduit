import 'dart:convert';
import 'dart:io';

/// A chat's folder, pin, archive and link, as Open WebUI's
/// `POST /{id}/folder`, `/{id}/pin`, `/{id}/archive` and `/{id}/share` (or its
/// `DELETE`) change them, over [stored] (the fake's
/// chats by id): the chat as it is now, or null when [path] is none of
/// them, or names a chat it does not hold.
Future<Object?> fakeOwuiEnvelopeRoute(
  HttpRequest request,
  String path,
  Map<String, Map<String, dynamic>> stored,
) async {
  // A chat moved into a folder, or out of any, as Open WebUI's
  // `/{id}/folder` does for its owner: unpinned, and unarchived into a
  // folder; the chat as it is now.
  final folder = RegExp(r'^/api/v1/chats/([^/]+)/folder$').firstMatch(path);
  if (folder != null && stored.containsKey(folder[1])) {
    final body = jsonDecode(
      await utf8.decoder.bind(request).join(),
    ) as Map<String, dynamic>;
    final row = stored[folder[1]]!;
    final folderId = body['folder_id'] as String?;
    row
      ..['folder_id'] = folderId
      ..['pinned'] = false;
    if (folderId != null) row['archived'] = false;
    return row;
  }
  // A chat's pin toggled, as Open WebUI's `/{id}/pin` does: the chat as
  // it is now.
  final pin = RegExp(r'^/api/v1/chats/([^/]+)/pin$').firstMatch(path);
  if (pin != null && stored.containsKey(pin[1])) {
    await request.drain<void>();
    final row = stored[pin[1]]!;
    row['pinned'] = row['pinned'] != true;
    return row;
  }
  final pinned = RegExp(r'^/api/v1/chats/([^/]+)/pinned$').firstMatch(path);
  if (pinned != null && stored.containsKey(pinned[1])) {
    return stored[pinned[1]]!['pinned'] == true;
  }
  // A chat's archive toggled, as Open WebUI's `/{id}/archive` does: the
  // chat as it is now.
  final archive = RegExp(r'^/api/v1/chats/([^/]+)/archive$').firstMatch(path);
  if (archive != null && stored.containsKey(archive[1])) {
    await request.drain<void>();
    final row = stored[archive[1]]!;
    row['archived'] = row['archived'] != true;
    return row;
  }
  final share = RegExp(r'^/api/v1/chats/([^/]+)/share$').firstMatch(path);
  if (share != null && stored.containsKey(share[1])) {
    await request.drain<void>();
    return stored[share[1]]!
      ..['share_id'] = request.method == 'DELETE' ? null : 'share-1';
  }
  return null;
}

/// `update_chat_by_id`'s guard (Open WebUI 0.13.2 and 0.13.4,
/// `models/chats.py`): an assistant message stored as not done, or sent
/// as not done, keeps its stored copy, whatever a save sends; the stored
/// copy is kept as it is, so a task still writing it goes on doing so. A
/// message the save leaves out stays, as does the current one when it names
/// none, and each message lists its replies anew, from their parents
/// (`merge_history`).
void keepUnfinishedAnswers(
  Map<String, dynamic> before,
  Map<String, dynamic> saved,
) {
  final stored = (before['history'] as Map?)?['messages'] as Map?;
  final history = saved['history'];
  if (stored == null ||
      history is! Map ||
      identical(history, before['history'])) {
    return;
  }
  final messages = <String, dynamic>{
    ...stored.cast<String, dynamic>(),
    ...?(history['messages'] as Map?)?.cast<String, dynamic>(),
  };
  for (final MapEntry(:key, :value) in stored.entries) {
    final sent = messages[key];
    if (value is Map &&
        value['role'] == 'assistant' &&
        (value['done'] == false || (sent is Map && sent['done'] == false))) {
      messages[key as String] = value;
    }
  }
  // In the stored maps themselves, which a running task still writes to.
  for (final message in messages.values) {
    (message as Map)['childrenIds'] = <String>[
      for (final MapEntry(:key, :value) in messages.entries)
        if ((value as Map)['parentId'] == message['id']) key,
    ];
  }
  saved['history'] = <String, dynamic>{
    ...(before['history'] as Map).cast<String, dynamic>(),
    ...history.cast<String, dynamic>(),
    'messages': messages,
  };
}
