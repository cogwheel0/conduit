import 'dart:convert';

import '../../features/direct_connections/services/direct_local_document_service.dart'
    show kDirectDocumentTextKey;
import '../../features/direct_connections/services/openrouter_file_annotations.dart'
    show kOpenRouterFileAnnotationsMetadataKey;

/// The text of a Hermes document in its file entry, in chats from before
/// Hermes files stayed in Hermes chats.
const String _hermesDocumentTextKey = 'hermes_extracted_text';

const Set<String> _fileTextKeys = {
  kDirectDocumentTextKey,
  _hermesDocumentTextKey,
};

/// [value], a chat or a message as JSON, as a server is sent it: without the
/// text this device read from a document, nor a provider's reading of a PDF.
/// The user gave those to a model, not to the server, and no other device can
/// use them. They stay in the stored row ([withStoredDeviceText]). Returns
/// [value] itself when there is nothing to take out.
Map<String, dynamic> withoutDeviceText(Map<String, dynamic> value) =>
    _without(value)! as Map<String, dynamic>;

Object? _without(Object? value) {
  if (value is Map) {
    Map<String, dynamic>? changed;
    for (final MapEntry(:key, value: held) in value.entries) {
      final left =
          _fileTextKeys.contains(key) ||
          key == kOpenRouterFileAnnotationsMetadataKey;
      final kept = left ? null : _without(held);
      if (!left && identical(kept, held)) continue;
      changed ??= {
        for (final entry in value.entries) '${entry.key}': entry.value,
      };
      left ? changed.remove(key) : changed['$key'] = kept;
    }
    return changed ?? value;
  }
  if (value is List) {
    List<dynamic>? changed;
    for (var i = 0; i < value.length; i++) {
      final kept = _without(value[i]);
      if (identical(kept, value[i])) continue;
      (changed ??= [...value])[i] = kept;
    }
    return changed ?? value;
  }
  return value;
}

/// [incoming], the next stored copy of a message, with the text of its
/// documents that only the copy it replaces ([stored], that copy's JSON) has,
/// each matched by the ids of its file. Text [incoming] brings stays. With
/// [fromServer] also a provider's reading of a PDF, which a copy made here
/// leaves out on purpose.
Map<String, dynamic> withStoredDeviceText(
  Map<String, dynamic> incoming,
  String? stored, {
  bool fromServer = false,
}) {
  // Most rows have neither; those are not decoded.
  if (stored == null ||
      !(_fileTextKeys.any((key) => stored.contains('"$key"')) ||
          fromServer &&
              stored.contains('"$kOpenRouterFileAnnotationsMetadataKey"'))) {
    return incoming;
  }
  final Object? earlier;
  try {
    earlier = jsonDecode(stored);
  } on FormatException {
    return incoming;
  }
  if (earlier is! Map) return incoming;
  final result = <String, dynamic>{...incoming};
  if ((incoming['files'], earlier['files']) case (
    final List files,
    final List known,
  )) {
    result['files'] = [for (final file in files) _withText(file, known)];
  }
  if (fromServer) {
    final metadata = incoming['metadata'];
    final known = earlier['metadata'];
    final reading = known is Map
        ? known[kOpenRouterFileAnnotationsMetadataKey]
        : null;
    if (reading != null && (metadata == null || metadata is Map)) {
      result['metadata'] = <String, dynamic>{
        kOpenRouterFileAnnotationsMetadataKey: reading,
        ...?(metadata as Map?)?.map((key, value) => MapEntry('$key', value)),
      };
    }
  }
  return result;
}

/// [files] of a message on screen, a server's copy of it, with the text its
/// earlier copy's files [known] have ([withStoredDeviceText]).
List<Map<String, dynamic>> filesWithDeviceText(
  List<Map<String, dynamic>> files,
  List<Map<String, dynamic>> known,
) => [for (final file in files) _withText(file, known)! as Map<String, dynamic>];

Object? _withText(Object? file, List<dynamic> known) {
  if (file is! Map) return file;
  for (final other in known) {
    if (other is! Map ||
        other['source'] != file['source'] ||
        other['id'] != file['id'] ||
        other['url'] != file['url']) {
      continue;
    }
    return <String, dynamic>{
      for (final key in _fileTextKeys) key: ?other[key],
      for (final entry in file.entries) '${entry.key}': entry.value,
    };
  }
  return file;
}
