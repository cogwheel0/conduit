import 'dart:convert';
import 'dart:typed_data';

import '../../features/direct_connections/services/direct_local_document_service.dart'
    show kDirectDocumentTextKey;
import '../../features/direct_connections/services/openrouter_file_annotations.dart'
    show kOpenRouterFileAnnotationsMetadataKey;
import '../../features/hermes/models/hermes_run_event.dart'
    show hermesApprovalBound;
import '../../models/answer_failure.dart' show withoutAnswerFailures;
import '../../models/chat_comparison.dart' show kRecoveryMarks;
import '../../models/chat_message.dart' show ChatMessage;

/// The text of a Hermes document in its file entry, in chats from before
/// Hermes files stayed in Hermes chats.
const String _hermesDocumentTextKey = 'hermes_extracted_text';

/// A message's Hermes approval, in its `metadata` (`kHermesApprovalMeta`).
const String _approvalKey = 'hermesApproval';

/// On a server's copy of an approval: its `summary` is not all of it.
const String kHermesApprovalSummaryCutKey = 'summaryCut';

/// What an approval says for this device's card alone.
const Set<String> _approvalTextKeys = {'summary', 'summaryHidden', 'reason'};

/// [approval] as a server is told of it: what Hermes said of the command where
/// it said something, else its beginning. The command can be long, and is for
/// who is asked to allow it here. A name cut in `subject` alone is not marked:
/// the card reads `summary`.
Map<dynamic, dynamic> _approvalAsSent(Map<dynamic, dynamic> approval) {
  final said = approval['reason'] ?? approval['summary'];
  final sent = said is String ? hermesApprovalBound(said, 512) : null;
  final subject = approval['subject'];
  final named = subject is String ? hermesApprovalBound(subject, 240) : subject;
  if (sent == approval['summary'] && named == subject) return approval;
  return {
    for (final MapEntry(:key, :value) in approval.entries)
      if (!_approvalTextKeys.contains(key)) '$key': value,
    'subject': ?named,
    'summary': ?sent,
    if (sent != approval['summary']) kHermesApprovalSummaryCutKey: true,
  };
}

/// [incoming], a message's metadata, with the text of its approval that only
/// [earlier], the copy it replaces, has in full.
Map<String, dynamic> _withApprovalOf(
  Map<String, dynamic> incoming,
  Map<dynamic, dynamic> earlier,
) {
  final approval = incoming[_approvalKey];
  final known = earlier[_approvalKey];
  if (approval is! Map ||
      approval[kHermesApprovalSummaryCutKey] != true ||
      known is! Map ||
      known[kHermesApprovalSummaryCutKey] == true ||
      known['approvalId'] != approval['approvalId'] ||
      known['runId'] != approval['runId']) {
    return incoming;
  }
  return {
    ...incoming,
    _approvalKey: {
      for (final MapEntry(:key, :value) in approval.entries)
        if (key != kHermesApprovalSummaryCutKey) '$key': value,
      'subject': ?known['subject'],
      for (final key in _approvalTextKeys) key: ?known[key],
    },
  };
}

const Set<String> _fileTextKeys = {
  kDirectDocumentTextKey,
  _hermesDocumentTextKey,
};

/// Where a file's text was read on this device. Only the Hermes key needs one
/// of these beside it: another service could use its name too.
const Set<String> _deviceSources = {'direct_local', 'hermes_local'};

/// [json], anything sent to an Open WebUI server, without the text this device
/// read from a document, a provider's reading of a PDF, and most of a command
/// Hermes asks about. The user gave the first two to a model, not to the
/// server, and no other device can use them. They stay in the stored row
/// ([withStoredDeviceText]). Taken only from the
/// entries of a `files` list and from a `metadata`. [json] itself is not
/// changed, and is returned when it holds none.
Object? withoutDeviceText(Object? json) =>
    _without(json, const {kOpenRouterFileAnnotationsMetadataKey});

/// [json], anything that leaves this device for a server or a file, without what is
/// this device's own: [withoutDeviceText], why an answer failed here, and the
/// [kRecoveryMarks].
Object? withoutDeviceOwn(Object? json) =>
    _without(withoutAnswerFailures(json), const {
      kOpenRouterFileAnnotationsMetadataKey,
      ...kRecoveryMarks,
    });

Object? _without(Object? json, Set<String> metadataKeys) {
  if (json is TypedData) return json;
  if (json is List) {
    List<Object?>? next;
    for (var i = 0; i < json.length; i++) {
      final kept = _without(json[i], metadataKeys);
      if (identical(kept, json[i])) continue;
      (next ??= List<Object?>.of(json))[i] = kept;
    }
    return next ?? json;
  }
  if (json is! Map) return json;
  Map<String, dynamic>? next;
  for (final MapEntry(:key, :value) in json.entries) {
    var kept = _without(value, metadataKeys);
    if (key == 'files' && kept is List && kept.any(_holdsText)) {
      kept = [
        for (final file in kept)
          _holdsText(file) ? _withoutKeys(file as Map, _textKeysOf(file)) : file,
      ];
    } else if (key == 'metadata' &&
        kept is Map &&
        metadataKeys.any(kept.containsKey)) {
      kept = _withoutKeys(kept, metadataKeys);
    }
    if (key == 'metadata' && kept is Map) {
      if (kept[_approvalKey] case final Map approval) {
        final sent = _approvalAsSent(approval);
        if (!identical(sent, approval)) {
          kept = {..._withoutKeys(kept, const {}), _approvalKey: sent};
        }
      }
    }
    if (identical(kept, value)) continue;
    next ??= _withoutKeys(json, const {});
    next['$key'] = kept;
  }
  return next ?? json;
}

bool _holdsText(Object? file) =>
    file is Map && _textKeysOf(file).any(file.containsKey);

Set<String> _textKeysOf(Map<dynamic, dynamic> file) =>
    _deviceSources.contains(file['source'])
    ? _fileTextKeys
    : const {kDirectDocumentTextKey};

Map<String, dynamic> _withoutKeys(Map<dynamic, dynamic> map, Set<String> keys) =>
    {
      for (final entry in map.entries)
        if (!keys.contains(entry.key)) '${entry.key}': entry.value,
    };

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
          stored.contains('"$_approvalKey"') ||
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
  return earlier is Map
      ? _withTextOf(incoming, earlier, fromServer: fromServer)
      : incoming;
}

/// [message], a server's copy of one on screen, with what [earlier], the copy
/// it replaces there, has of [withStoredDeviceText].
ChatMessage messageWithDeviceText(ChatMessage message, ChatMessage earlier) {
  final known = {'files': earlier.files, 'metadata': earlier.metadata};
  if (identical(withoutDeviceText(known), known)) return message;
  final kept = _withTextOf(
    {'files': message.files, 'metadata': message.metadata},
    known,
    fromServer: true,
  );
  return message.copyWith(
    files: (kept['files'] as List?)?.cast<Map<String, dynamic>>(),
    metadata: kept['metadata'] as Map<String, dynamic>?,
  );
}

Map<String, dynamic> _withTextOf(
  Map<String, dynamic> incoming,
  Map<dynamic, dynamic> earlier, {
  required bool fromServer,
}) {
  final result = <String, dynamic>{...incoming};
  if ((incoming['files'], earlier['files']) case (
    final List files,
    final List known,
  )) {
    result['files'] = [for (final file in files) _withText(file, known)];
  }
  if ((incoming['metadata'], earlier['metadata']) case (
    final Map metadata,
    final Map known,
  ) when metadata.containsKey(_approvalKey)) {
    result['metadata'] = _withApprovalOf(
      metadata.map((key, value) => MapEntry('$key', value)),
      known,
    );
  }
  if (fromServer) {
    final metadata = result['metadata'];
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

Object? _withText(Object? file, List<dynamic> known) {
  if (file is! Map || (file['id'] ?? file['url']) == null) return file;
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
