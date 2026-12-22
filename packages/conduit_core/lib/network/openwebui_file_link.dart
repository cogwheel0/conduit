import 'package:conduit_core/network/server_origin.dart';

final RegExp _filePath = RegExp(
  r'^/api/v1/files/([A-Za-z0-9_-]{1,128})(?:/content)?$',
);

/// The id of the file a link in a message names on the account's own Open
/// WebUI server, whose saved addresses are [serverUrls]; null for any other
/// link, and with no address.
///
/// Such a link is `/api/v1/files/{id}` or `/api/v1/files/{id}/content`, as
/// the server's tools write it, or the same under one of the addresses in
/// full: its scheme, host, port and base path. The text is a model's, so only
/// the id leaves here: the caller builds the request itself, and nothing else
/// of the link (its host, its query) reaches a client holding the credentials.
///
/// The cases are in `test/fixtures/openwebui_file_link.json`, for every UI
/// with a copy of this rule.
String? openWebUiLinkedFileId(
  String link, {
  required Iterable<String> serverUrls,
}) {
  final text = link.trim();
  final uri = Uri.tryParse(text);
  // A browser reads a backslash as a slash, so `/\host` is another site.
  if (uri == null || text.contains(r'\')) return null;
  for (final address in serverUrls) {
    final server = Uri.tryParse(address.trim());
    if (server == null || server.host.isEmpty) continue;
    final path = _pathOn(server, address, uri, text);
    final id = path == null ? null : _filePath.firstMatch(path)?.group(1);
    if (id != null) return id;
  }
  return null;
}

/// The path of [uri] on [server], below its base path; null when it is not
/// on it.
String? _pathOn(Uri server, String address, Uri uri, String text) {
  if (!uri.hasScheme && !uri.hasAuthority) return uri.path;
  if (!uri.hasScheme ||
      uri.userInfo.isNotEmpty ||
      !imageUrlIsServerOrigin(address, text)) {
    return null;
  }
  final base = server.path.replaceFirst(RegExp(r'/+$'), '');
  return uri.path.startsWith('$base/') ? uri.path.substring(base.length) : null;
}
