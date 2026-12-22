import 'package:conduit_core/network/server_origin.dart';

final RegExp _filePath = RegExp(
  r'^/api/v1/files/([A-Za-z0-9_-]{1,128})(?:/content)?$',
);

/// The id of the file a link in a message names on the account's own Open
/// WebUI server at [serverUrl], or null for any other link.
///
/// Such a link is `/api/v1/files/{id}` or `/api/v1/files/{id}/content`, as
/// the server's tools write it, or the same under the server's full address:
/// its scheme, host, port and base path. The text is a model's, so only the
/// id leaves here: the caller builds the request itself, and nothing else of
/// the link (its host, its query) reaches a client holding the credentials.
String? openWebUiLinkedFileId(String link, {required String? serverUrl}) {
  final text = link.trim();
  final uri = Uri.tryParse(text);
  final server = Uri.tryParse(serverUrl?.trim() ?? '');
  // A browser reads a backslash as a slash, so `/\host` is another site.
  if (uri == null || server == null || text.contains(r'\')) return null;
  if (!uri.hasScheme && !uri.hasAuthority) {
    return _filePath.firstMatch(uri.path)?.group(1);
  }
  if (!uri.hasScheme ||
      uri.userInfo.isNotEmpty ||
      !imageUrlIsServerOrigin(serverUrl, text)) {
    return null;
  }
  final base = server.path.replaceFirst(RegExp(r'/+$'), '');
  if (!uri.path.startsWith('$base/')) return null;
  return _filePath.firstMatch(uri.path.substring(base.length))?.group(1);
}
