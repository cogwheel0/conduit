/// Whether [imageUrl] is on the server at [serverBaseUrl]: a path on it
/// (`/static/x.png`), or an http(s) address with the server's scheme, host
/// and port. Requests to it may carry the account's credential; a picture
/// anywhere else is another site's.
bool imageUrlIsServerOrigin(String? serverBaseUrl, String imageUrl) {
  if (serverBaseUrl == null || serverBaseUrl.isEmpty) return false;
  final serverUri = Uri.tryParse(serverBaseUrl.trim());
  if (serverUri == null || !_isHttpScheme(serverUri.scheme)) return false;
  if (serverUri.host.isEmpty) return false;

  final imageUri = Uri.tryParse(imageUrl.trim());
  if (imageUri == null) return false;
  if (!imageUri.hasScheme && imageUri.host.isEmpty) return true;

  final imageScheme = imageUri.scheme.isEmpty
      ? serverUri.scheme.toLowerCase()
      : imageUri.scheme.toLowerCase();
  if (!_isHttpScheme(imageScheme)) return false;

  return imageScheme == serverUri.scheme.toLowerCase() &&
      imageUri.host.toLowerCase() == serverUri.host.toLowerCase() &&
      _effectivePort(imageUri, imageScheme) ==
          _effectivePort(serverUri, serverUri.scheme.toLowerCase());
}

/// The path the server at [server] is served under (`/webui`), or nothing.
String serverPathPrefix(Uri server) =>
    server.path.replaceFirst(RegExp(r'/+$'), '');

/// The path of [link] on the server at [serverUrl], below any path the server is
/// served under, without its query; null when the link is not on it.
///
/// A link is on it as a path alone (the server doesn't know the path it is
/// served under, so such a link never holds it), or with the server's scheme,
/// host, port and path in full. The link is untrusted text: one naming a user,
/// or holding a backslash, which a browser reads as a slash (`/\host` is
/// another site), is on no server.
String? pathOnServer(String serverUrl, String link) {
  final server = Uri.tryParse(serverUrl.trim());
  final text = link.trim();
  final uri = Uri.tryParse(text);
  if (server == null ||
      server.host.isEmpty ||
      uri == null ||
      text.contains(r'\')) {
    return null;
  }
  if (!uri.hasScheme && !uri.hasAuthority) return uri.path;
  if (!uri.hasScheme ||
      uri.userInfo.isNotEmpty ||
      !imageUrlIsServerOrigin(serverUrl, text)) {
    return null;
  }
  final base = serverPathPrefix(server);
  return uri.path.startsWith('$base/') ? uri.path.substring(base.length) : null;
}

/// The full address of [path], which the server at [serverUrl] gives without
/// its host (`/api/v1/files/f1/content`), or null with no usable server.
///
/// Joined, not resolved: a server under a path (`https://host/webui`) doesn't
/// know that path, so what it gives never holds it, and resolving would lose
/// it. A redirect's `Location` is the other kind: resolve that.
///
/// An address with a scheme, in any case (`HTTPS://cdn.example/p.png`), is
/// complete and comes back as it is.
///
/// The cases are in `test/fixtures/server_address.json`, for every UI with a
/// copy of this rule.
String? joinServerAddress(String? serverUrl, String path) {
  if (Uri.tryParse(path)?.hasScheme ?? false) return path;
  final server = Uri.tryParse(serverUrl?.trim() ?? '');
  if (server == null || !_isHttpScheme(server.scheme) || server.host.isEmpty) {
    return null;
  }
  final root = serverUrl!
      .trim()
      .split(RegExp('[?#]'))
      .first
      .replaceFirst(RegExp(r'/+$'), '');
  return path.startsWith('/') ? '$root$path' : '$root/$path';
}

bool _isHttpScheme(String scheme) {
  final lower = scheme.toLowerCase();
  return lower == 'http' || lower == 'https';
}

int? _effectivePort(Uri uri, String scheme) {
  if (uri.hasPort) return uri.port;
  return switch (scheme) {
    'http' => 80,
    'https' => 443,
    _ => null,
  };
}
