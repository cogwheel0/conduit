// Utility functions for handling file data in chat messages.
// Used by both user and assistant message widgets.

const Set<String> _imageFileExtensions = {
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'svg',
  'avif',
  'heic',
  'tiff',
  'tif',
};

/// The image files every phone's viewer draws, by extension. Another image
/// is told by the type its server declares, or stays a file to share.
const Set<String> _drawableImageExtensions = {
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'svg',
};

const Set<String> _videoFileExtensions = {
  'mp4',
  'mov',
  'avi',
  'mkv',
  'webm',
  'm4v',
  '3gp',
  'flv',
  'wmv',
};

/// Infers a media kind from a URL or path via its extension.
/// Returns 'image', 'video', or 'file'. Extensionless file IDs (e.g.
/// `/api/v1/files/<uuid>/content`) resolve to 'file'.
String inferFileTypeFromUrl(String url) {
  final normalized = url.split('#').first.split('?').first.toLowerCase();
  final dotIndex = normalized.lastIndexOf('.');
  if (dotIndex < 0) {
    return 'file';
  }
  final extension = normalized.substring(dotIndex + 1);
  if (_imageFileExtensions.contains(extension)) {
    return 'image';
  }
  if (_videoFileExtensions.contains(extension)) {
    return 'video';
  }
  return 'file';
}

/// Returns true when a file entry is explicitly or implicitly a video.
/// A server-declared `content_type` (top-level or `meta.content_type`) wins;
/// otherwise `type: 'video'` or a video extension in the URL or filename
/// marks a video. The extension overrides `type: 'image'` because tool
/// output saved before videos had their own type was always labelled image.
bool isVideoFile(dynamic file) {
  if (file is! Map) return false;

  final meta = file['meta'];
  for (final declared in [
    file['content_type'],
    if (meta is Map) meta['content_type'],
  ]) {
    final contentType = declared?.toString().toLowerCase() ?? '';
    if (contentType.startsWith('video/')) return true;
    if (contentType.startsWith('image/')) return false;
  }

  final type = file['type']?.toString().toLowerCase() ?? '';
  if (type == 'video') return true;

  final url = file['url'];
  if (url is String && url.isNotEmpty && !url.startsWith('data:')) {
    if (inferFileTypeFromUrl(url) == 'video') return true;
  }
  final name = file['filename'] ?? file['name'];
  if (name is String && name.isNotEmpty) {
    return inferFileTypeFromUrl(name) == 'video';
  }
  return false;
}

/// Checks if a file map represents an image.
/// Matches OpenWebUI behavior: type === 'image' OR content_type starts with
/// 'image/', unless the entry is a video.
bool isImageFile(dynamic file) {
  if (file is! Map) return false;
  if (isVideoFile(file)) return false;
  if (file['type'] == 'image') return true;
  final contentType = file['content_type']?.toString() ?? '';
  return contentType.startsWith('image/');
}

/// Whether a file named [name] is an image the viewer draws. A bare `png`
/// counts, for a file already said to be an image.
bool isDrawableImageName(String name) =>
    _drawableImageExtensions.contains(name.toLowerCase().split('.').last);

/// What a client that knows no type sends for a file.
const _typesOfAnything = {'application/octet-stream', 'binary/octet-stream'};

/// The type a server's file [record] gives it, lower-cased; empty when it gives
/// none.
String declaredFileType(Map<dynamic, dynamic> record) {
  final meta = record['meta'] ?? record['metadata'];
  Object? type;
  for (final of in [if (meta is Map) meta, record]) {
    type ??=
        of['content_type'] ?? of['mimeType'] ?? of['mime_type'] ?? of['mime'];
  }
  return '${type ?? ''}'.trim().toLowerCase();
}

/// Whether a server's file [record] (`GET /api/v1/files/{id}`) is an image:
/// by the type it declares, else by its name ([isDrawableImageName]), since
/// Open WebUI stores no type for an upload that gave none.
bool isImageFileRecord(Map<String, dynamic> record) {
  final type = declaredFileType(record);
  if (isVideoFile({...record, 'content_type': type})) return false;
  final declared = type.split(';').first.trim();
  if (declared.startsWith('image/')) return true;
  if (declared.isNotEmpty && !_typesOfAnything.contains(declared)) return false;
  final meta = record['meta'] ?? record['metadata'];
  final name =
      '${record['filename'] ?? record['name'] ?? (meta is Map ? meta['name'] : null) ?? ''}';
  return name.contains('.') && isDrawableImageName(name);
}

/// The name to show for [file], a message's or a server's own record of one;
/// null when it has none. The one a person gave comes first: a server can keep
/// an upload under a `filename` of its own, with the person's in `meta.name`.
/// For showing only: it may lack the ending that tells what the file is.
String? chatFileName(Object? file) {
  if (file is! Map) return null;
  final meta = file['meta'];
  for (final value in [
    file['name'],
    if (meta is Map) meta['name'],
    file['filename'],
  ]) {
    final name = value?.toString().trim() ?? '';
    if (name.isNotEmpty) return name;
  }
  return chatFileName(file['file']);
}

/// A web page or a video a message refers to, as [webReferenceOf] reads it.
/// [address] is null for one that must not be opened.
typedef WebReference = ({String? title, Uri? address});

/// [file] as a web reference, null when it is a file. Its `url` is an address
/// out on the web, which no server knows as a file's id: a page that was
/// attached (`type: text`), or any other that is not where Open WebUI keeps a
/// file. That one is a file on whichever host, as a server can be reached by
/// several addresses. It is a remote text: only http and https are opened.
WebReference? webReferenceOf(Object? file) {
  final url = getFileUrl(file)?.trim();
  if (file is! Map || url == null) return null;
  final uri = Uri.tryParse(url);
  final page = file['type'] == 'text' && (uri?.hasScheme ?? true);
  if (!page && _openWebUiFileUrl.hasMatch(uri?.path ?? url)) return null;
  final web =
      uri != null &&
      const {'http', 'https'}.contains(uri.scheme) &&
      uri.host.isNotEmpty;
  if (!web && !page) return null;
  return (
    title: chatFileName(file['file']) ?? chatFileName(file),
    address: web ? uri : null,
  );
}

/// Extracts the file URL or ID from a file map.
/// OpenWebUI stores either a full URL, data URL, or just the file ID.
///
/// Returns the URL/ID string, or null if the file has no valid URL.
String? getFileUrl(dynamic file) {
  if (file is! Map) return null;
  final url = file['url'];
  if (url == null) return null;
  return url.toString();
}

final RegExp _openWebUiFileUrl = RegExp(r'/api/v1/files/([^/]+)(?:/content)?$');

/// The id a chat file shows under: taken from its URL, a bare file id or an
/// Open WebUI file path, whose query (a token, say) is no part of it. Null
/// for a file with no URL, which shows nothing.
String? chatFileShownId(dynamic file) {
  final url = getFileUrl(file);
  if (url == null) return null;
  if (!url.contains('/api/v1/files/')) return url;
  final path = Uri.tryParse(url)?.path ?? url;
  return _openWebUiFileUrl.firstMatch(path)?.group(1) ?? url;
}

/// A reply's [stored] files, then each of [shown] (files the model showed
/// with Open WebUI's display_file tool) that is not shown already: by a
/// stored file that has a URL to show, or, while the reply stores no files,
/// by one of its [attachmentIds]. A stored file with no URL shows nothing,
/// so the file it names still shows.
List<dynamic> chatFilesWithShown(
  List<dynamic>? stored,
  List<Map<String, dynamic>> shown, {
  List<String>? attachmentIds,
}) {
  final shownIds = <String>{
    for (final file in stored ?? const <dynamic>[])
      if (file is Map && chatFileShownId(file) != null) ...[
        chatFileShownId(file)!,
        for (final key in const ['id', 'file_id'])
          if (file[key] is String) file[key] as String,
      ],
    if (stored == null || stored.isEmpty) ...?attachmentIds,
  };
  return <dynamic>[
    ...?stored,
    for (final file in shown)
      if (!shownIds.contains(file['id'])) file,
  ];
}

/// The kinds of Open WebUI library item the web client attaches to a
/// message by reference: the item lives on the server, not in a file.
enum LibraryAttachmentKind { canvas, artifact, chat, collection }

/// A library item on a message: its kind and the name the server gave it.
typedef LibraryAttachment = ({LibraryAttachmentKind kind, String name});

/// Whether [file] is a library item (by its `type`), named or not. Such an
/// entry's `id` is the item's, never a file's, so it is never loaded.
bool isLibraryAttachment(Object? file) =>
    file is Map && _libraryKinds.containsKey(file['type']);

/// [file] as a library item, or null when it is not one or has no name.
/// The name is the server's text, shown as plain text only.
LibraryAttachment? libraryAttachmentOf(Object? file) {
  if (file is! Map) return null;
  final kind = _libraryKinds[file['type']];
  if (kind == null) return null;
  for (final key in const ['name', 'title']) {
    final value = file[key];
    if (value is String && value.trim().isNotEmpty) {
      return (kind: kind, name: value.trim());
    }
  }
  return null;
}

final Map<Object?, LibraryAttachmentKind> _libraryKinds = {
  for (final kind in LibraryAttachmentKind.values) kind.name: kind,
};
