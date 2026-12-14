import 'dart:convert';
import 'dart:io';

/// A chat's folder, pin and archive, as Open WebUI's `POST /{id}/folder`,
/// `/{id}/pin` and `/{id}/archive` change them, over [stored] (the fake's
/// chats by id): the chat as it is now, or null when [path] is none of
/// them, or names a chat it does not hold.
Future<Map<String, dynamic>?> fakeOwuiEnvelopeRoute(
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
  // A chat's archive toggled, as Open WebUI's `/{id}/archive` does: the
  // chat as it is now.
  final archive = RegExp(r'^/api/v1/chats/([^/]+)/archive$').firstMatch(path);
  if (archive != null && stored.containsKey(archive[1])) {
    await request.drain<void>();
    final row = stored[archive[1]]!;
    row['archived'] = row['archived'] != true;
    return row;
  }
  return null;
}
