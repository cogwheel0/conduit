import 'dart:convert';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show ChatBlobMapper;
import 'package:conduit_core/database/chat_database_repository.dart'
    show kChatStorageKindMetadataKey;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart'
    show tetherRelayFailureByCode;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart'
    show kTetherRelayErrorKey, tetherRelayFailureFromJson;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_markdown/conduit_markdown.dart';

import '../utils/message_tree_utils.dart' as message_tree;
import '../features/chat/utils/server_written_messages.dart'
    show serverWrittenChatsOf, serverWrittenKindOf, serverWrittenProcessesOf;
import '../utils/openwebui_source_parser.dart';
import 'direct_replay_output.dart';
import 'semantic_message_builder.dart';
import 'structured_output.dart';
import 'structured_output_renderer.dart';

/// Utilities for converting OpenWebUI conversation payloads into JSON maps
/// that match the app's `Conversation` / `ChatMessage` schemas. All helpers
/// here are isolate-safe (they only work with primitive JSON types) so they
/// can be executed inside a background worker.

const _uuid = Uuid();

/// The chat's own `chat.params`. Only a nested `chat` object carries it; list
/// summaries without one read as no overrides.
Map<String, dynamic> _chatParams(Object? chatObject) =>
    openWebUiChatParamsFrom(chatObject is Map ? chatObject['params'] : null);

/// The chat's checklist: `todos` from Open WebUI 0.14.0, `tasks` before.
List<dynamic>? _chatChecklist(Map<String, dynamic> chatData) {
  final list = chatData['todos'] ?? chatData['tasks'];
  return list is List ? list : null;
}

Map<String, dynamic> parseConversationSummary(Map<String, dynamic> chatData) {
  final id = (chatData['id'] ?? '').toString();
  final title = _stringOr(chatData['title'], 'Chat');

  final updatedAtRaw = chatData['updated_at'] ?? chatData['updatedAt'];
  final createdAtRaw = chatData['created_at'] ?? chatData['createdAt'];
  final lastReadAt = _parseOptionalTimestamp(
    chatData['last_read_at'] ?? chatData['lastReadAt'],
  );

  final pinned = _safeBool(chatData['pinned']) ?? false;
  final archived = _safeBool(chatData['archived']) ?? false;
  final shareId = chatData['share_id']?.toString();
  final folderId = chatData['folder_id']?.toString();

  String? systemPrompt;
  final chatObject = chatData['chat'];
  if (chatObject is Map<String, dynamic>) {
    final value = chatObject['system'];
    if (value is String && value.trim().isNotEmpty) {
      systemPrompt = value;
    }
  } else if (chatData['system'] is String) {
    final value = (chatData['system'] as String).trim();
    if (value.isNotEmpty) systemPrompt = value;
  }

  return <String, dynamic>{
    'id': id,
    'title': title,
    'createdAt': _parseTimestamp(createdAtRaw).toIso8601String(),
    'updatedAt': _parseTimestamp(updatedAtRaw).toIso8601String(),
    'lastReadAt': lastReadAt?.toIso8601String(),
    'model': chatData['model']?.toString(),
    'systemPrompt': systemPrompt,
    'chatParams': _chatParams(chatObject),
    'messages': const <Map<String, dynamic>>[],
    'metadata': {
      ..._withoutLibreChatProvenance(_coerceJsonMap(chatData['metadata'])),
      'openwebui_tasks': ?_chatChecklist(chatData),
    },
    'pinned': pinned,
    'archived': archived,
    'shareId': shareId,
    'folderId': folderId,
    'tags': _chatTags(chatData),
    'userId': chatData['user_id']?.toString(),
  };
}

Map<String, dynamic> parseFullConversation(Map<String, dynamic> chatData) {
  final id = (chatData['id'] ?? '').toString();
  final title = _stringOr(chatData['title'], 'Chat');

  final updatedAt = _parseTimestamp(
    chatData['updated_at'] ?? chatData['updatedAt'],
  );
  final createdAt = _parseTimestamp(
    chatData['created_at'] ?? chatData['createdAt'],
  );
  final lastReadAt = _parseOptionalTimestamp(
    chatData['last_read_at'] ?? chatData['lastReadAt'],
  );
  final pinned = _safeBool(chatData['pinned']) ?? false;
  final archived = _safeBool(chatData['archived']) ?? false;
  final shareId = chatData['share_id']?.toString();
  final folderId = chatData['folder_id']?.toString();

  String? systemPrompt;
  final chatObject = chatData['chat'];
  if (chatObject is Map<String, dynamic>) {
    final value = chatObject['system'];
    if (value is String && value.trim().isNotEmpty) {
      systemPrompt = value;
    }
  } else if (chatData['system'] is String) {
    final value = (chatData['system'] as String).trim();
    if (value.isNotEmpty) systemPrompt = value;
  }

  String? model;
  var savedModels = const <String>[];
  Map<String, dynamic>? historyMessagesMap;
  List<Map<String, dynamic>>? messagesList;

  // As Open WebUI's web client reads a chat (`chatContent.history ??=
  // convertMessagesToHistory(chatContent.messages)`), the top-level
  // `messages` list is the chat only when it has no history: its message
  // delete empties the history and leaves that list as the last write left
  // it.
  var hasHistory = false;
  if (chatObject is Map<String, dynamic>) {
    final history = chatObject['history'];
    hasHistory = history != null;
    if (history is Map<String, dynamic>) {
      if (history['messages'] is Map<String, dynamic>) {
        historyMessagesMap = history['messages'] as Map<String, dynamic>;
        messagesList = _buildMessagesListFromHistory(history);
      }
    }

    if (!hasHistory && chatObject['messages'] is List) {
      messagesList = _listMessagesWithIds(chatObject['messages'] as List);
    }

    final models = chatObject['models'];
    if (models is List && models.isNotEmpty) {
      model = models.first?.toString();
    }
    savedModels = _coerceStringList(models);
  }

  if (!hasHistory &&
      (messagesList == null || messagesList.isEmpty) &&
      chatData['messages'] is List) {
    messagesList = (chatData['messages'] as List)
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  final messages = <Map<String, dynamic>>[];
  if (messagesList != null) {
    var index = 0;
    while (index < messagesList.length) {
      final msgData = Map<String, dynamic>.from(messagesList[index]);
      final historyMsg = historyMessagesMap != null
          ? (historyMessagesMap[msgData['id']] as Map<String, dynamic>?)
          : null;

      final toolCalls = _extractToolCalls(msgData, historyMsg);
      if ((msgData['role']?.toString() ?? '') == 'assistant' &&
          toolCalls != null) {
        final results = <Map<String, dynamic>>[];
        var j = index + 1;
        while (j < messagesList.length) {
          final nextRaw = messagesList[j];
          if ((nextRaw['role']?.toString() ?? '') != 'tool') break;
          results.add({
            'tool_call_id': nextRaw['tool_call_id']?.toString(),
            'content': nextRaw['content'],
            if (nextRaw.containsKey('files')) 'files': nextRaw['files'],
            if (nextRaw.containsKey('embeds')) 'embeds': nextRaw['embeds'],
          });
          j++;
        }

        final synthesized = _synthesizeToolDetailsFromToolCallsWithResults(
          toolCalls,
          results,
        );
        final merged = Map<String, dynamic>.from(msgData);
        if (synthesized.isNotEmpty) {
          merged['content'] = synthesized;
        }

        final parsed = _parseOpenWebUIMessageToJson(
          merged,
          historyMsg: historyMsg,
        );
        // Add versions from siblings
        _addVersionsFromSiblings(parsed, msgData, historyMessagesMap);
        messages.add(parsed);
        index = j;
        continue;
      }

      final parsed = _parseOpenWebUIMessageToJson(
        msgData,
        historyMsg: historyMsg,
      );
      // Add versions from siblings
      _addVersionsFromSiblings(parsed, msgData, historyMessagesMap);
      messages.add(parsed);
      index++;
    }
  }

  return <String, dynamic>{
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'lastReadAt': lastReadAt?.toIso8601String(),
    'model': model,
    'systemPrompt': systemPrompt,
    'chatParams': _chatParams(chatObject),
    'messages': messages,
    'metadata': {
      ..._withoutLibreChatProvenance(_coerceJsonMap(chatData['metadata'])),
      'openwebui_tasks': ?_chatChecklist(chatData),
      // The full saved `chat.models` list; `model` above projects only its
      // first entry. A multi-model chat keeps one id per slot, in order.
      if (savedModels.length > 1) kConversationModelsMetadataKey: savedModels,
    },
    'pinned': pinned,
    'archived': archived,
    'shareId': shareId,
    'folderId': folderId,
    'tags': _chatTags(chatData),
    'userId': chatData['user_id']?.toString(),
  };
}

List<Map<String, dynamic>>? _extractToolCalls(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  final toolCallsRaw =
      msgData['tool_calls'] ??
      historyMsg?['tool_calls'] ??
      historyMsg?['toolCalls'];
  if (toolCallsRaw is List) {
    return toolCallsRaw.whereType<Map>().map(_coerceJsonMap).toList();
  }
  return null;
}

/// Add versions from sibling messages (alternative responses with same parent).
/// Siblings are stored in `_siblings` by `_buildMessagesListFromHistory`.
void _addVersionsFromSiblings(
  Map<String, dynamic> parsed,
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMessagesMap,
) {
  final siblings = msgData['_siblings'];
  if (siblings is! List || siblings.isEmpty) return;

  final versions = <Map<String, dynamic>>[];
  for (final siblingData in siblings) {
    if (siblingData is! Map<String, dynamic>) continue;

    final siblingId = siblingData['id']?.toString();
    final historyMsg = historyMessagesMap != null && siblingId != null
        ? (historyMessagesMap[siblingId] as Map<String, dynamic>?)
        : null;

    // Parse the sibling as a version
    final version = _parseSiblingAsVersion(siblingData, historyMsg: historyMsg);
    if (version != null) {
      versions.add(version);
    }
  }

  if (versions.isNotEmpty) {
    parsed['versions'] = <Map<String, dynamic>>[
      ...?(parsed['versions'] as List<Map<String, dynamic>>?),
      ...versions,
    ];
  }

  // Siblings fold into versions, which keep no `done`; partial text must not
  // pass for a finished answer, so the group's unfinished ids ride along.
  final unfinished = <String>[
    for (final answer in [
      msgData,
      ...siblings.whereType<Map<String, dynamic>>(),
    ])
      if (_answerReportedUnfinished(
        answer,
        historyMessagesMap?[answer['id']?.toString()],
      ))
        answer['id'].toString(),
  ];
  if (unfinished.isNotEmpty) {
    final authors = <String, String>{
      for (final answer in [
        msgData,
        ...siblings.whereType<Map<String, dynamic>>(),
      ])
        if (unfinished.contains(answer['id']?.toString()) &&
            answer['user_id'] is String &&
            (answer['user_id'] as String).isNotEmpty)
          answer['id'].toString(): answer['user_id'] as String,
    };
    parsed['metadata'] = <String, dynamic>{
      ..._coerceJsonMap(parsed['metadata']),
      kMessageUnfinishedAnswersMetadataKey: unfinished,
      if (authors.isNotEmpty) kMessageUnfinishedAnswerAuthorsMetadataKey: authors,
    };
  }
}

/// Whether the server says this answer is not done: an explicit `done: false`,
/// never one that merely has no marker, and never once either copy says done.
bool _answerReportedUnfinished(Map<String, dynamic> msgData, Object? history) {
  final historyMsg = history is Map ? history : null;
  final done = [msgData['done'], historyMsg?['done']].map(_safeBool);
  return !done.contains(true) && done.contains(false);
}

({List<String>? attachmentIds, List<Map<String, dynamic>>? files})
_parseOpenWebUiFiles(Object? raw) {
  if (raw is! List) {
    return (attachmentIds: null, files: null);
  }

  final attachmentIds = <String>[];
  final files = <Map<String, dynamic>>[];
  for (final entry in raw) {
    if (entry is! Map) continue;

    // Open WebUI file/context entries are protocol descriptors, not a fixed
    // display-only shape. Retrieval can depend on an id, context mode, or
    // nested file data, so retain the complete JSON-compatible descriptor.
    final descriptor = _coerceJsonMap(entry);
    // Transport headers in a persisted conversation are remote input. Image
    // renderers derive authentication from the configured server instead;
    // retaining payload-supplied headers here could forward credentials to an
    // arbitrary descriptor URL when a conversation or sibling is opened.
    descriptor.remove('headers');
    if (descriptor['type'] != null) {
      files.add(descriptor);
    }

    // attachmentIds is Conduit's legacy uploaded-file projection. Derive it
    // independently so that its requirements never decide whether a complete
    // Open WebUI descriptor survives the conversation round-trip.
    if (descriptor['file_id'] != null) {
      attachmentIds.add(descriptor['file_id'].toString());
    } else if (descriptor['type'] != null && descriptor['url'] != null) {
      final url = descriptor['url'].toString();
      // Handle all URL formats:
      // 1. /api/v1/files/{id} and /api/v1/files/{id}/content (old format)
      // 2. Just a file ID like "abc-123-def" (new OpenWebUI format)
      final match = RegExp(r'/api/v1/files/([^/]+)(?:/content)?$')
          .firstMatch(url);
      if (match != null) {
        attachmentIds.add(match.group(1)!);
      } else if (!url.startsWith('data:') &&
          !url.startsWith('http') &&
          !url.startsWith('/') &&
          url.isNotEmpty) {
        attachmentIds.add(url);
      }
    }
  }

  return (
    attachmentIds: attachmentIds.isEmpty ? null : attachmentIds,
    files: files.isEmpty ? null : files,
  );
}

/// Parse a sibling message as a ChatMessageVersion JSON map.
Map<String, dynamic>? _parseSiblingAsVersion(
  Map<String, dynamic> msgData, {
  Map<String, dynamic>? historyMsg,
}) {
  // Extract content (same logic as _parseOpenWebUIMessageToJson)
  dynamic content = msgData['content'];
  if ((content == null || (content is String && content.isEmpty)) &&
      historyMsg != null &&
      historyMsg['content'] != null) {
    content = historyMsg['content'];
  }

  var contentString = '';
  if (content is List) {
    final buffer = StringBuffer();
    for (final entry in content) {
      if (entry is Map && entry['type'] == 'text') {
        final text = entry['text']?.toString();
        if (text != null && text.isNotEmpty) {
          buffer.write(text);
        }
      }
    }
    contentString = buffer.toString();
  } else {
    contentString = content?.toString() ?? '';
  }

  if (historyMsg != null) {
    final histContent = historyMsg['content'];
    if (histContent is String && histContent.length > contentString.length) {
      contentString = histContent;
    }
  }

  final outputItems = _effectiveOutputItems(msgData, historyMsg);
  final role = _resolveRole(msgData);
  final metadata = _extractOpenWebUiMessageMetadata(
    msgData,
    historyMsg: historyMsg,
    role: role,
  );
  final directReplayResolution = _resolveDirectReplayForMessage(
    msgData,
    historyMsg: historyMsg,
    outputItems: outputItems,
    role: role,
    metadata: metadata,
    content: contentString,
  );
  final directReplay = directReplayResolution.replay;
  if (directReplay != null) {
    contentString = directReplayResolution.content;
  } else if (outputItems.isNotEmpty) {
    final outputBlocks = parseOpenWebUIStructuredOutput(outputItems);
    if (_isDirectTransport(metadata)) {
      final outputContent = _mergeContentWithStructuredOutput(
        contentString,
        outputBlocks,
        preserveSemanticDetails: false,
      );
      if (outputContent.isNotEmpty) contentString = outputContent;
    } else {
      // ContentRenderer.svelte uses output whenever it exists. Choosing the
      // longer legacy content can resurrect an old answer or erase its tools
      // on reload after the live structured projection was already correct.
      contentString = _renderStructuredOutput(
        outputBlocks,
        preserveSemanticDetails: true,
      );
    }
  }

  // Extract files
  final effectiveFiles = msgData['files'] ?? historyMsg?['files'];
  final files = _parseOpenWebUiFiles(effectiveFiles).files;

  final embeds = normalizeEmbedList(msgData['embeds'] ?? historyMsg?['embeds']);

  // Extract other fields
  final sourcesRaw = historyMsg != null
      ? historyMsg['sources'] ?? historyMsg['citations']
      : msgData['sources'] ?? msgData['citations'];
  final followUpsRaw = historyMsg != null
      ? historyMsg['followUps'] ?? historyMsg['follow_ups']
      : msgData['followUps'] ?? msgData['follow_ups'];
  final codeExecRaw = historyMsg != null
      ? historyMsg['codeExecutions'] ?? historyMsg['code_executions']
      : msgData['codeExecutions'] ?? msgData['code_executions'];
  final rawUsage = _coerceJsonMap(historyMsg?['usage'] ?? msgData['usage']);
  final errorData = _extractErrorData(msgData, historyMsg);
  final modelName = _extractOpenWebUiModelName(msgData, historyMsg);

  return <String, dynamic>{
    'id': (msgData['id'] ?? _uuid.v4()).toString(),
    'content': contentString,
    'timestamp': _parseTimestamp(msgData['timestamp']).toIso8601String(),
    if ((msgData['model'] ?? historyMsg?['model']) != null)
      'model': (msgData['model'] ?? historyMsg?['model']).toString(),
    'modelName': ?modelName,
    'files': ?files,
    if (embeds.isNotEmpty) 'embeds': embeds,
    'sources': _parseSourcesField(sourcesRaw),
    'followUps': _coerceStringList(followUpsRaw),
    'codeExecutions': _parseCodeExecutionsField(codeExecRaw),
    if (rawUsage.isNotEmpty) 'usage': rawUsage,
    if (outputItems.isNotEmpty) 'output': outputItems,
    'error': ?errorData,
    'modelIdx': ?_extractModelIdx(msgData, historyMsg),
    'merged': ?_extractMergedResponse(msgData, historyMsg),
  };
}

/// Extract error data from OpenWebUI message format.
/// OpenWebUI stores errors in a separate 'error' field with 'content' inside.
/// Returns a map suitable for ChatMessageError.fromJson().
Map<String, dynamic>? _extractErrorData(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  final data = _extractErrorContent(msgData, historyMsg);
  final errorRaw = msgData['error'] ?? historyMsg?['error'];
  // What this app saved with the error, else a relay's code in what Open
  // WebUI saved: only the code is kept from the whole of it.
  final relay =
      (errorRaw is Map
          ? tetherRelayFailureFromJson(errorRaw[kTetherRelayErrorKey])
          : null) ??
      tetherRelayFailureByCode(errorRaw);
  if (data == null || relay == null) return data;
  return {...data, kTetherRelayErrorKey: relay.name};
}

Map<String, dynamic>? _extractErrorContent(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  // Check msgData first, then historyMsg
  final errorRaw = msgData['error'] ?? historyMsg?['error'];
  if (errorRaw == null) return null;

  // Handle different error formats from OpenWebUI
  if (errorRaw is Map) {
    // Most common: { error: { content: "error message" } }
    final content = errorRaw['content'];
    if (content is String && content.isNotEmpty) {
      return {'content': content};
    }
    // Alternative: { error: { message: "error message" } }
    final message = errorRaw['message'];
    if (message is String && message.isNotEmpty) {
      return {'content': message};
    }
    // Nested error: { error: { error: { message: "..." } } }
    final nestedError = errorRaw['error'];
    if (nestedError is Map) {
      final nestedMessage = nestedError['message'];
      if (nestedMessage is String && nestedMessage.isNotEmpty) {
        return {'content': nestedMessage};
      }
    }
    // FastAPI detail format: { detail: "..." }
    final detail = errorRaw['detail'];
    if (detail is String && detail.isNotEmpty) {
      return {'content': detail};
    }
    // If it's a map but we couldn't extract content, still return an error
    // to indicate there was an error (matches legacy error === true behavior)
    return const {'content': null};
  } else if (errorRaw is String && errorRaw.isNotEmpty) {
    // Simple string error
    return {'content': errorRaw};
  } else if (errorRaw == true) {
    // Legacy format: error === true means content IS the error message
    // Return a marker so the UI knows this is an error message
    return const {'content': null};
  }

  return null;
}

/// [metadata] without LibreChat-owned keys or a LibreChat backend marker,
/// which only a LibreChat sync may write, and without a claim on the store
/// the chat lives in, which only the app's own loads may stamp.
Map<String, dynamic> _withoutLibreChatProvenance(
  Map<String, dynamic> metadata,
) {
  if (metadata['backend'] != kLibreChatTransport &&
      !metadata.keys.any(isLibreChatMetadataKey) &&
      !metadata.containsKey(kChatStorageKindMetadataKey)) {
    return metadata;
  }
  return <String, dynamic>{
    for (final entry in metadata.entries)
      if (!isLibreChatMetadataKey(entry.key) &&
          entry.key != kChatStorageKindMetadataKey &&
          !(entry.key == 'backend' && entry.value == kLibreChatTransport))
        entry.key: entry.value,
  };
}

Map<String, dynamic>? _extractOpenWebUiMessageMetadata(
  Map<String, dynamic> msgData, {
  Map<String, dynamic>? historyMsg,
  required String role,
}) {
  final metadata = <String, dynamic>{
    ..._coerceJsonMap(msgData['metadata']),
    ..._coerceJsonMap(historyMsg?['metadata']),
  };

  // Hermes transport/approval metadata is app-owned runtime provenance. Never
  // let an OpenWebUI payload manufacture authenticated Hermes actions.
  metadata.removeWhere(
    (key, _) => key.toString().toLowerCase().startsWith('hermes'),
  );
  if (metadata['transport'] == 'hermesRun') {
    metadata.remove('transport');
  }
  // Nor LibreChat ones: its stop, regenerate and approval routes follow the
  // same markers.
  metadata.removeWhere((key, _) => isLibreChatMetadataKey(key));
  if (metadata['transport'] == kLibreChatTransport) {
    metadata.remove('transport');
  }

  // Derived from this snapshot's `done` flags by _addVersionsFromSiblings. A
  // copy that came back round-trip through the server is stale, and would keep
  // answers live that the server has since finished.
  metadata.remove(kMessageUnfinishedAnswersMetadataKey);
  metadata.remove(kMessageUnfinishedAnswerAuthorsMetadataKey);
  metadata.remove(kMessageServerUnfinishedMetadataKey);
  if (role == 'assistant' && _answerReportedUnfinished(msgData, historyMsg)) {
    metadata[kMessageServerUnfinishedMetadataKey] = true;
  }

  if (role == 'assistant' &&
      _extractErrorData(msgData, historyMsg) != null &&
      !_isDirectTransport(metadata)) {
    metadata['openwebuiRecoverableError'] =
        (historyMsg?['done'] ?? msgData['done']) != true;
  }

  // The server's word wins; without it, an author a local checkpoint kept
  // stays.
  final rawAuthor = historyMsg?['user_id'] ?? msgData['user_id'];
  if (rawAuthor is String && rawAuthor.trim().isNotEmpty) {
    metadata[kMessageAuthorIdMetadataKey] = rawAuthor.trim();
  }

  final rawParentId = historyMsg?['parentId'] ?? msgData['parentId'];
  if (rawParentId != null) {
    final parentId = rawParentId.toString().trim();
    if (parentId.isNotEmpty) {
      metadata['parentId'] = parentId;
    }
  }

  final rawChildrenIds = historyMsg?['childrenIds'] ?? msgData['childrenIds'];
  if (rawChildrenIds is List) {
    metadata['childrenIds'] = rawChildrenIds
        .map((child) => child?.toString().trim() ?? '')
        .where((child) => child.isNotEmpty)
        .toList(growable: false);
  }

  final rawModels = historyMsg?['models'] ?? msgData['models'];
  if (role == 'user' && rawModels is List) {
    final models = rawModels
        .map((model) => model?.toString().trim() ?? '')
        .where((model) => model.isNotEmpty)
        .toList(growable: false);
    if (models.isNotEmpty) {
      metadata['models'] = models;
    }
  }

  final modelName = _extractOpenWebUiModelName(msgData, historyMsg);
  if (modelName != null) {
    metadata['modelName'] = modelName;
  }

  if (role == 'assistant') {
    // Which slot of a multi-model turn this answer belongs to, and the merge
    // Open WebUI saved on it. Both live beside the content, never in place of
    // it; the raw message row keeps every other key as it was.
    final modelIdx = _extractModelIdx(msgData, historyMsg);
    if (modelIdx != null) metadata[kMessageModelIdxMetadataKey] = modelIdx;
    final merged = _extractMergedResponse(msgData, historyMsg);
    if (merged != null) metadata[kMessageMergedMetadataKey] = merged;
  }

  // What a realtime call spoke for this message. Open WebUI stores it in the
  // message's `meta`, which is the only copy read back.
  metadata.remove(kMessageVoiceMetadataKey);
  final meta = historyMsg?['meta'] ?? msgData['meta'];
  final voice = meta is Map ? meta['voice'] : null;
  if (voice is Map) metadata[kMessageVoiceMetadataKey] = _coerceJsonMap(voice);

  // A sub-agent's or a timer's pending message is the server's own, not one
  // the user is waiting on. Open WebUI answers a held message only while
  // nothing answers it, and keeps the status on one regenerated meanwhile.
  metadata.remove(kMessageHeldByServerMetadataKey);
  final children = historyMsg?['childrenIds'] ?? msgData['childrenIds'];
  if (role == 'user' &&
      meta is Map &&
      meta['status'] == 'pending' &&
      meta['internal'] != true &&
      (children is! List || children.isEmpty)) {
    metadata[kMessageHeldByServerMetadataKey] = true;
  }

  // The user's thumbs up (1) or down (-1), and the evaluation record it was
  // filed under. Open WebUI keeps both on the message, so a rating made in
  // its web client shows here, and one made here updates the same record.
  final annotation = historyMsg?['annotation'] ?? msgData['annotation'];
  if (annotation is Map && annotation['rating'] is num) {
    metadata[kMessageRatingMetadataKey] = (annotation['rating'] as num).toInt();
  }
  final feedbackId = historyMsg?['feedbackId'] ?? msgData['feedbackId'];
  if (feedbackId is String && feedbackId.isNotEmpty) {
    metadata[kMessageFeedbackIdMetadataKey] = feedbackId;
  }

  return metadata.isEmpty ? null : metadata;
}

/// A chat's tag ids, wherever this payload keeps them.
///
/// Open WebUI's authoritative copy is `meta.tags` on the chat row; a
/// top-level `tags` (older payloads, the list envelope) and the blob's own
/// `tags` are fallbacks, in that order.
List<String> _chatTags(Map<String, dynamic> chatData) {
  final meta = _coerceJsonMap(chatData['meta']);
  for (final candidate in <Object?>[
    meta['tags'],
    chatData['tags'],
    _coerceJsonMap(chatData['chat'])['tags'],
  ]) {
    final tags = _coerceStringList(candidate);
    if (tags.isNotEmpty) return tags;
  }
  return const <String>[];
}

int? _extractModelIdx(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  for (final candidate in [historyMsg?['modelIdx'], msgData['modelIdx']]) {
    final value = switch (candidate) {
      final int number => number,
      final double number when number == number.truncateToDouble() =>
        number.toInt(),
      final String text => int.tryParse(text.trim()),
      _ => null,
    };
    if (value != null && value >= 0) return value;
  }
  return null;
}

Map<String, dynamic>? _extractMergedResponse(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  final raw = historyMsg?['merged'] ?? msgData['merged'];
  if (raw is! Map || raw.isEmpty) return null;
  return _coerceJsonMap(raw);
}

/// Where a message's rating lives in its metadata: 1, -1, or absent.
const String kMessageRatingMetadataKey = 'rating';

/// The Open WebUI evaluation record a message's rating was filed under.
const String kMessageFeedbackIdMetadataKey = 'feedbackId';

String? _extractOpenWebUiModelName(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  // Walk candidates in priority order, skipping null AND empty/whitespace
  // values so an empty `modelName` does not shadow a populated `model_name`.
  for (final candidate in [
    historyMsg?['modelName'],
    historyMsg?['model_name'],
    msgData['modelName'],
    msgData['model_name'],
  ]) {
    final value = candidate?.toString().trim();
    if (value != null && value.isNotEmpty) {
      return value;
    }
  }
  return null;
}

Map<String, dynamic> _parseOpenWebUIMessageToJson(
  Map<String, dynamic> msgData, {
  Map<String, dynamic>? historyMsg,
}) {
  dynamic content = msgData['content'];
  if ((content == null || (content is String && content.isEmpty)) &&
      historyMsg != null &&
      historyMsg['content'] != null) {
    content = historyMsg['content'];
  }

  var contentString = '';
  if (content is List) {
    final buffer = StringBuffer();
    for (final entry in content) {
      if (entry is Map && entry['type'] == 'text') {
        final text = entry['text']?.toString();
        if (text != null && text.isNotEmpty) {
          buffer.write(text);
        }
      }
    }
    contentString = buffer.toString();
    if (contentString.trim().isEmpty) {
      final synthesized = _synthesizeToolDetailsFromContentArray(content);
      if (synthesized.isNotEmpty) {
        contentString = synthesized;
      }
    }
  } else {
    contentString = content?.toString() ?? '';
  }

  if (historyMsg != null) {
    final histContent = historyMsg['content'];
    if (histContent is String && histContent.length > contentString.length) {
      contentString = histContent;
    } else if (histContent is List) {
      final buf = StringBuffer();
      for (final entry in histContent) {
        if (entry is Map && entry['type'] == 'text') {
          final text = entry['text']?.toString();
          if (text != null && text.isNotEmpty) {
            buf.write(text);
          }
        }
      }
      final combined = buf.toString();
      if (combined.length > contentString.length) {
        contentString = combined;
      }
    }
  }

  final toolCallsList = _extractToolCalls(msgData, historyMsg);
  if (contentString.trim().isEmpty && toolCallsList != null) {
    final synthesized = _synthesizeToolDetailsFromToolCalls(toolCallsList);
    if (synthesized.isNotEmpty) {
      contentString = synthesized;
    }
  }

  final role = _resolveRole(msgData);
  final extractedMetadata = _extractOpenWebUiMessageMetadata(
    msgData,
    historyMsg: historyMsg,
    role: role,
  );
  var metadata = <String, dynamic>{...?extractedMetadata};
  final outputItems = _effectiveOutputItems(msgData, historyMsg);
  final directReplayResolution = _resolveDirectReplayForMessage(
    msgData,
    historyMsg: historyMsg,
    outputItems: outputItems,
    role: role,
    metadata: metadata,
    content: contentString,
  );
  metadata = directReplayResolution.metadata!;
  final directReplay = directReplayResolution.replay;
  if (directReplay != null) {
    contentString = directReplayResolution.content;
    if (!directReplayResolution.preserveIncompletePresentation) {
      metadata[kConduitDirectRawAssistantContentMetadataKey] =
          directReplay.text;
    }
  } else if (outputItems.isNotEmpty) {
    if (_hasTerminalDirectReplayProvenance(
      msgData,
      historyMsg: historyMsg,
      role: role,
      metadata: metadata,
    )) {
      // Open WebUI's Continue Response flow replaces this assistant's output
      // in place. Once a non-empty output is no longer our exact mirror, its
      // old raw replay cache must not survive the replacement.
      metadata.remove(kConduitDirectRawAssistantContentMetadataKey);
      metadata.remove(kConduitDirectRawAssistantReasoningMetadataKey);
    }
    final outputBlocks = parseOpenWebUIStructuredOutput(outputItems);
    if (_isDirectTransport(metadata)) {
      final outputContent = _mergeContentWithStructuredOutput(
        contentString,
        outputBlocks,
        preserveSemanticDetails: false,
      );
      if (outputContent.isNotEmpty) contentString = outputContent;
    } else {
      contentString = _renderStructuredOutput(
        outputBlocks,
        preserveSemanticDetails: true,
      );
    }
  }

  // Extract error field from OpenWebUI - preserve it separately for round-trip
  final errorData = _extractErrorData(msgData, historyMsg);
  final meta = historyMsg?['meta'] ?? msgData['meta'];

  final effectiveFiles = msgData['files'] ?? historyMsg?['files'];
  final parsedFiles = _parseOpenWebUiFiles(effectiveFiles);
  final attachmentIds = parsedFiles.attachmentIds;
  final files = parsedFiles.files;
  final embeds = normalizeEmbedList(msgData['embeds'] ?? historyMsg?['embeds']);

  final statusHistoryRaw = historyMsg != null
      ? historyMsg['statusHistory'] ?? historyMsg['status_history']
      : msgData['statusHistory'] ?? msgData['status_history'];
  final followUpsRaw = historyMsg != null
      ? historyMsg['followUps'] ?? historyMsg['follow_ups']
      : msgData['followUps'] ?? msgData['follow_ups'];
  final codeExecRaw = historyMsg != null
      ? historyMsg['codeExecutions'] ?? historyMsg['code_executions']
      : msgData['codeExecutions'] ?? msgData['code_executions'];
  final sourcesRaw = historyMsg != null
      ? historyMsg['sources'] ?? historyMsg['citations']
      : msgData['sources'] ?? msgData['citations'];

  // Parse usage data - Open WebUI stores this in 'usage' field on messages
  final rawUsage = _coerceJsonMap(historyMsg?['usage'] ?? msgData['usage']);
  final Map<String, dynamic>? usage = rawUsage.isEmpty ? null : rawUsage;

  // Where the chat was compacted: Open WebUI writes `contextSummary`; its
  // reader also takes `context_summary`.
  final summary = <Object?>[
    historyMsg?['contextSummary'],
    historyMsg?['context_summary'],
    msgData['contextSummary'],
    msgData['context_summary'],
  ].whereType<String>().where((s) => s.trim().isNotEmpty).firstOrNull;

  return <String, dynamic>{
    'id': (msgData['id'] ?? _uuid.v4()).toString(),
    'role': role,
    'content': contentString,
    'timestamp': _parseTimestamp(msgData['timestamp']).toIso8601String(),
    'model': (msgData['model'] ?? historyMsg?['model'])?.toString(),
    'isStreaming': _resolveIsStreaming(msgData, historyMsg),
    'attachmentIds': ?attachmentIds,
    'files': ?files,
    if (embeds.isNotEmpty) 'embeds': embeds,
    'metadata': metadata,
    'statusHistory': _parseStatusHistoryField(statusHistoryRaw),
    'followUps': _coerceStringList(followUpsRaw),
    'codeExecutions': _parseCodeExecutionsField(codeExecRaw),
    'sources': _parseSourcesField(sourcesRaw),
    'usage': usage,
    // Open WebUI keeps regenerations as sibling rows, added afterwards by
    // _addVersionsFromSiblings. Conduit's own local chats (Direct) regenerate
    // in place and store the earlier responses on the message itself.
    'versions': <Map<String, dynamic>>[
      if (msgData['versions'] case final List<dynamic> stored)
        for (final version in stored)
          if (version is Map) _storedVersion(version),
    ],
    if (outputItems.isNotEmpty) 'output': outputItems,
    'error': ?errorData,
    'contextSummary': ?summary,
    'serverWritten': ?serverWrittenKindOf(role, meta)?.name,
    'serverWrittenChats': ?serverWrittenChatsOf(role, meta),
    'serverWrittenProcesses': ?serverWrittenProcessesOf(role, meta),
  };
}

/// A version stored on the message itself. Its files go through the same
/// sanitizer as every other message, so a stored attachment can't carry
/// remote-supplied request headers to its image fetch.
Map<String, dynamic> _storedVersion(Map<dynamic, dynamic> raw) {
  final version = _coerceJsonMap(raw);
  if (version.containsKey('files')) {
    final files = _parseOpenWebUiFiles(version['files']).files;
    if (files == null) {
      version.remove('files');
    } else {
      version['files'] = files;
    }
  }
  return version;
}

/// Resolves the live-stream flag against the completion marker.
///
/// `done` is Open WebUI's completion marker and `isStreaming` is Conduit's
/// local run checkpoint. Open WebUI merges server-side finalizations into the
/// stored message (`{**existing, **update}`), so a backend that writes
/// `done: true` leaves an earlier client `isStreaming: true` in place. Treating
/// that pair as live restores a finished reply as streaming and puts the Stop
/// button back on an idle chat, so the completion marker wins.
///
/// The marker only ever moves from unset or `false` to `true`, and the flat
/// message list can lag the history entry it projects. Either envelope
/// reporting completion therefore settles the message.
bool _resolveIsStreaming(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  if (_safeBool(msgData['isStreaming']) != true) return false;
  final done =
      _safeBool(msgData['done']) == true ||
      _safeBool(historyMsg?['done']) == true;
  return !done;
}

String _resolveRole(Map<String, dynamic> msgData) {
  if (msgData['role'] != null) {
    return msgData['role'].toString();
  }
  if (msgData['model'] != null) {
    return 'assistant';
  }
  return 'user';
}

/// The messages [chatData] stores, each under the id the parser gives it:
/// a history's messages by their key (whatever `id` an entry carries), or,
/// for a chat with no history, its top-level list's entries as
/// [ChatBlobMapper.listEntryIds] names them. For a reader of a chat's raw
/// words that must name a message as [parseFullConversation] does.
Map<String, Map<String, dynamic>> storedMessagesById(
  Map<String, dynamic> chatData,
) {
  final chatObject = chatData['chat'];
  if (chatObject is Map<String, dynamic>) {
    final history = chatObject['history'];
    if (history != null) {
      final messages = history is Map ? history['messages'] : null;
      return messages is Map ? _historyMessagesById(messages) : const {};
    }
    if (chatObject['messages'] is List) {
      final listed = _listMessagesWithIds(chatObject['messages'] as List);
      if (listed.isNotEmpty) {
        return {for (final m in listed) m['id'] as String: m};
      }
    }
  }
  final top = chatData['messages'];
  return {
    if (top is List)
      for (final m in top.whereType<Map<String, dynamic>>())
        if (m['id'] case final String id) id: m,
  };
}

/// A history's messages by their key, each entry's `id` set to it.
Map<String, Map<String, dynamic>> _historyMessagesById(
  Map<dynamic, dynamic> raw,
) {
  final byId = <String, Map<String, dynamic>>{};
  raw.forEach((key, value) {
    final id = message_tree.normalizeMessageId(key);
    if (id == null || value is! Map) return;
    byId[id] = _coerceJsonMap(value)..['id'] = id;
  });
  return byId;
}

/// A chat's top-level `messages` [list], named as a push names them, so a
/// turn sent under one is sent under the message the server is given.
List<Map<String, dynamic>> _listMessagesWithIds(List list) {
  final ids = ChatBlobMapper.listEntryIds(list);
  return [
    for (final (index, entry) in list.indexed)
      if (entry is Map<String, dynamic> && ids[index] != null)
        {...entry, 'id': ids[index]},
  ];
}

/// Build the message chain from history, following parent links from currentId.
/// Also collects sibling messages (alternative versions) for each message.
List<Map<String, dynamic>> _buildMessagesListFromHistory(
  Map<String, dynamic> history,
) {
  final rawMessagesMap = history['messages'];
  if (rawMessagesMap is! Map) {
    return const [];
  }

  final messagesMap = _historyMessagesById(rawMessagesMap);
  final currentId = message_tree.openWebUiShownMessageId(
    messagesMap,
    history['currentId']?.toString(),
  );
  if (currentId == null) {
    return const [];
  }

  final chain = message_tree.chainToRoot<Map<String, dynamic>>(
    currentId,
    messagesById: messagesMap,
    parentIdOf: message_tree.rawMessageParentId,
  );

  // For each message in the chain, find sibling versions
  // Siblings are other children of the same parent
  for (final msg in chain) {
    final msgId = message_tree.normalizeMessageId(msg['id']);
    if (msgId == null) continue;

    final siblings = message_tree.sameRoleSiblings<Map<String, dynamic>>(
      messageId: msgId,
      message: msg,
      messagesById: messagesMap,
      parentIdOf: message_tree.rawMessageParentId,
      childrenIdsOf: message_tree.rawMessageChildrenIds,
      roleOf: message_tree.rawMessageRole,
    );
    if (siblings.isNotEmpty) {
      msg['_siblings'] = siblings;
    }
  }

  return chain;
}

DateTime _parseTimestamp(dynamic timestamp) {
  if (timestamp == null) return DateTime.now();
  if (timestamp is int) {
    final ts = timestamp > 1000000000000 ? timestamp : timestamp * 1000;
    return DateTime.fromMillisecondsSinceEpoch(ts);
  }
  if (timestamp is String) {
    final parsedInt = int.tryParse(timestamp);
    if (parsedInt != null) {
      final ts = parsedInt > 1000000000000 ? parsedInt : parsedInt * 1000;
      return DateTime.fromMillisecondsSinceEpoch(ts);
    }
    return DateTime.tryParse(timestamp) ?? DateTime.now();
  }
  if (timestamp is double) {
    final ts = timestamp > 1000000000000
        ? timestamp.round()
        : (timestamp * 1000).round();
    return DateTime.fromMillisecondsSinceEpoch(ts);
  }
  return DateTime.now();
}

DateTime? _parseOptionalTimestamp(dynamic timestamp) {
  if (timestamp == null) return null;
  if (timestamp is String && timestamp.trim().isEmpty) return null;
  return _parseTimestamp(timestamp);
}

List<Map<String, dynamic>> _parseStatusHistoryField(dynamic raw) {
  if (raw is List) {
    final results = <Map<String, dynamic>>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      try {
        results.add(_coerceJsonMap(entry));
      } catch (_) {
        // Skip malformed status entries to prevent error boundary
      }
    }
    return results;
  }
  return const <Map<String, dynamic>>[];
}

List<String> _coerceStringList(dynamic raw) {
  if (raw is List) {
    return raw
        .whereType<dynamic>()
        .map((value) => value?.toString().trim() ?? '')
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }
  if (raw is String && raw.trim().isNotEmpty) {
    return [raw.trim()];
  }
  return const <String>[];
}

List<Map<String, dynamic>> _parseCodeExecutionsField(dynamic raw) {
  if (raw is List) {
    return raw
        .whereType<Map>()
        .map((entry) => _coerceJsonMap(entry))
        .toList(growable: false);
  }
  return const <Map<String, dynamic>>[];
}

List<Map<String, dynamic>> _parseSourcesField(dynamic raw) {
  final normalized = _coerceSourcesList(raw);
  if (normalized == null || normalized.isEmpty) {
    return const <Map<String, dynamic>>[];
  }

  final parsed = parseOpenWebUISourceList(normalized);
  if (parsed.isNotEmpty) {
    return parsed
        .map((reference) => reference.toJson())
        .toList(growable: false);
  }

  return normalized
      .whereType<Map>()
      .map(_coerceJsonMap)
      .toList(growable: false);
}

List<dynamic>? _coerceSourcesList(dynamic raw) {
  if (raw is List) {
    return raw;
  }
  if (raw is Iterable) {
    return raw.toList(growable: false);
  }
  if (raw is Map) {
    return [raw];
  }
  if (raw is String && raw.isNotEmpty) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded;
      }
      if (decoded is Map) {
        return [decoded];
      }
    } catch (_) {}
  }
  return null;
}

Map<String, dynamic> _coerceJsonMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value.map((key, v) => MapEntry(key.toString(), _coerceJsonValue(v)));
  }
  if (value is Map) {
    final result = <String, dynamic>{};
    value.forEach((key, v) {
      result[key.toString()] = _coerceJsonValue(v);
    });
    return result;
  }
  return <String, dynamic>{};
}

dynamic _coerceJsonValue(dynamic value) {
  if (value is Map) {
    return _coerceJsonMap(value);
  }
  if (value is List) {
    return value.map(_coerceJsonValue).toList();
  }
  return value;
}

List<Map<String, dynamic>> _normalizeOutputItems(dynamic raw) {
  if (raw is! List) return const [];
  final items = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is Map) {
      items.add(_coerceJsonMap(item));
    }
  }
  return List<Map<String, dynamic>>.unmodifiable(items);
}

List<Map<String, dynamic>> _effectiveOutputItems(
  Map<String, dynamic> msgData,
  Map<String, dynamic>? historyMsg,
) {
  final directItems = _normalizeOutputItems(msgData['output']);
  if (directItems.isNotEmpty || historyMsg == null) {
    return directItems;
  }
  return _normalizeOutputItems(historyMsg['output']);
}

ConduitDirectReplayOutputMirror? _trustedDirectReplayOutput(
  Map<String, dynamic> msgData, {
  required Map<String, dynamic>? historyMsg,
  required List<Map<String, dynamic>> outputItems,
  required String role,
  required Map<String, dynamic>? metadata,
}) {
  if (!_hasTerminalDirectReplayProvenance(
    msgData,
    historyMsg: historyMsg,
    role: role,
    metadata: metadata,
  )) {
    return null;
  }
  return parseConduitDirectReplayOutput(outputItems);
}

({
  String content,
  Map<String, dynamic>? metadata,
  ConduitDirectReplayOutputMirror? replay,
  bool preserveIncompletePresentation,
})
_resolveDirectReplayForMessage(
  Map<String, dynamic> msgData, {
  required Map<String, dynamic>? historyMsg,
  required List<Map<String, dynamic>> outputItems,
  required String role,
  required Map<String, dynamic>? metadata,
  required String content,
}) {
  final replay = _trustedDirectReplayOutput(
    msgData,
    historyMsg: historyMsg,
    outputItems: outputItems,
    role: role,
    metadata: metadata,
  );
  if (replay == null) {
    return (
      content: content,
      metadata: metadata,
      replay: null,
      preserveIncompletePresentation: false,
    );
  }

  final preserveIncompletePresentation =
      replay.isIncompleteAnswerSentinel &&
      metadata?[kConduitDirectRawAssistantContentMetadataKey] is String &&
      (metadata?[kConduitDirectRawAssistantContentMetadataKey] as String)
          .trim()
          .isEmpty;
  final presentation =
      _restoreStrippedDirectPresentation(
        content,
        replay: replay,
        outputItems: outputItems,
        metadata: metadata,
      ) ??
      content;
  return (
    content: _reconcileDirectReplayContent(
      presentation,
      metadata: metadata,
      replayText: replay.text,
      preserveIncompletePresentation: preserveIncompletePresentation,
    ),
    metadata: metadata,
    replay: replay,
    preserveIncompletePresentation: preserveIncompletePresentation,
  );
}

/// Rebuilds the reasoning and tool sections of a direct answer that was
/// stored with only its mirror text, or returns null when [content] is not
/// that stripped form.
///
/// Until the mirror recognised tool calls from every direct adapter, a turn
/// whose tools came from the OpenAI-compatible or Apple adapter was persisted
/// with `content` set to the mirror text alone (`persistedMessageContent`).
/// Its raw reasoning is still in the metadata and its tool calls in the
/// output, so both sections come back here, laid out as
/// `DirectStreamingAccumulator.render` lays them out. The reasoning's
/// duration was never stored, so the section has none.
String? _restoreStrippedDirectPresentation(
  String content, {
  required ConduitDirectReplayOutputMirror replay,
  required List<Map<String, dynamic>> outputItems,
  required Map<String, dynamic>? metadata,
}) {
  if (content != replay.text) return null;
  final rawReasoning =
      metadata?[kConduitDirectRawAssistantReasoningMetadataKey];
  final reasoning = rawReasoning is String ? rawReasoning.trim() : '';
  final results = <String, Map<String, dynamic>>{
    for (final item in outputItems)
      if (item['type'] == 'function_call_output')
        item['call_id'] as String: item,
  };
  final blocks = <SemanticMessageBlock>[
    if (reasoning.isNotEmpty)
      SemanticDetailsBlock.reasoning(text: reasoning, done: true),
    for (final item in outputItems)
      if (item['type'] == 'function_call')
        SemanticDetailsBlock.toolCall(
          id: item['id'] as String,
          name: item['name'] as String,
          arguments: item['arguments'],
          done: results.containsKey(item['id']),
          result: results[item['id']]?['output'],
          isError: results[item['id']]?['error'] == true,
        ),
  ];
  if (blocks.isEmpty) return null;
  return <String>[
    for (final block in blocks) renderSemanticMessageBlocks([block]),
    if (!replay.isIncompleteAnswerSentinel)
      renderSemanticMessageBlocks([SemanticTextBlock(replay.text)]),
  ].where((part) => part.isNotEmpty).join('\n');
}

/// Direct connections talk to the provider without Open WebUI, so their model
/// text never carries Open WebUI's semantic `<details>` blocks and must keep
/// every tag escaped.
bool _isDirectTransport(Map<String, dynamic>? metadata) =>
    metadata?['transport'] == kConduitDirectTransport;

bool _hasTerminalDirectReplayProvenance(
  Map<String, dynamic> msgData, {
  required Map<String, dynamic>? historyMsg,
  required String role,
  required Map<String, dynamic>? metadata,
}) =>
    role.trim().toLowerCase() == 'assistant' &&
    metadata?['transport'] == kConduitDirectTransport &&
    _safeBool(msgData['done'] ?? historyMsg?['done']) == true &&
    _safeBool(msgData['isStreaming'] ?? historyMsg?['isStreaming']) != true;

String _reconcileDirectReplayContent(
  String content, {
  required Map<String, dynamic>? metadata,
  required String replayText,
  bool preserveIncompletePresentation = false,
}) {
  if (preserveIncompletePresentation) return content;
  final replayPresentation = renderSemanticMessageBlocks(<SemanticMessageBlock>[
    SemanticTextBlock(replayText),
  ]);
  final priorRaw = metadata?[kConduitDirectRawAssistantContentMetadataKey];
  if (priorRaw == replayText ||
      content == replayPresentation ||
      content.endsWith('\n$replayPresentation')) {
    return content;
  }

  if (priorRaw is String) {
    final priorPresentation = renderSemanticMessageBlocks(
      <SemanticMessageBlock>[SemanticTextBlock(priorRaw)],
    );
    if (content == priorPresentation) return replayPresentation;
    final suffix = '\n$priorPresentation';
    if (content.endsWith(suffix)) {
      return '${content.substring(0, content.length - suffix.length)}'
          '\n$replayPresentation';
    }
  }

  // The mirror is the edited provider-facing answer. If the prior display
  // cannot be separated safely from stale answer text, prefer the edit alone
  // instead of presenting or replaying two divergent answers.
  return replayPresentation;
}

/// Renders structured output the way the live stream does, except that a
/// Direct transport's answer text keeps every tag escaped
/// ([preserveSemanticDetails] false).
String _renderStructuredOutput(
  List<StructuredOutputBlock> outputBlocks, {
  required bool preserveSemanticDetails,
  String? replacementText,
}) {
  final blocks = structuredOutputBlocksToSemanticMessage(
    outputBlocks,
    replacementText: replacementText,
  );
  return renderSemanticMessageBlocks(
    preserveSemanticDetails
        ? blocks
        : <SemanticMessageBlock>[
            for (final block in blocks)
              block is SemanticTextBlock
                  ? SemanticTextBlock(block.text)
                  : block,
          ],
  );
}

String _mergeContentWithStructuredOutput(
  String content,
  List<StructuredOutputBlock> outputBlocks, {
  required bool preserveSemanticDetails,
}) {
  final hasDetails = structuredOutputBlocksContainDetails(outputBlocks);
  var baseContent = stripRenderedSemanticDetails(content);
  final strippedSemanticDetails = baseContent != content;
  // Content carrying rendered <details> wrappers is markdown Conduit already
  // escaped once (the /api/chat/completed payload persists into the chat).
  // Re-escaping it shows literal `&lt;` entities, and its longer escaped
  // length shifts the offsets tool/reasoning blocks are spliced back at
  // (issue #728). Restore the plain text before merging; code regions (and
  // semantic blocks the escaper passed through) were never escaped and stay
  // untouched.
  if (strippedSemanticDetails) {
    baseContent = unescapeRenderedAnswerText(
      baseContent,
      preserveSemanticDetails: preserveSemanticDetails,
    );
  }
  final outputPlainText = structuredOutputBlocksPlainText(outputBlocks);
  final hasOutputPlainText = outputPlainText.trim().isNotEmpty;
  final outputTextIsAuthoritative =
      hasOutputPlainText && outputPlainText.length > baseContent.length;
  final effectiveContent = outputTextIsAuthoritative
      ? outputPlainText
      : baseContent;

  if (effectiveContent.trim().isEmpty) {
    return _renderStructuredOutput(
      outputBlocks,
      preserveSemanticDetails: preserveSemanticDetails,
    );
  }
  if (hasDetails) {
    return _renderStructuredOutput(
      outputBlocks,
      preserveSemanticDetails: preserveSemanticDetails,
      replacementText: effectiveContent,
    );
  }
  if (outputTextIsAuthoritative) {
    return _renderStructuredOutput(
      outputBlocks,
      preserveSemanticDetails: preserveSemanticDetails,
    );
  }
  if (strippedSemanticDetails) {
    if (hasOutputPlainText && !baseContent.contains(outputPlainText)) {
      return _renderStructuredOutput(
        outputBlocks,
        preserveSemanticDetails: preserveSemanticDetails,
      );
    }
    return renderSemanticMessageBlocks([
      preserveSemanticDetails
          ? SemanticTextBlock.openWebUI(baseContent)
          : SemanticTextBlock(baseContent),
    ]);
  }
  return '';
}

String _stringOr(dynamic value, String fallback) {
  if (value is String && value.isNotEmpty) {
    return value;
  }
  return fallback;
}

/// Safely parse a boolean from various formats (bool, String, int).
bool? _safeBool(dynamic value) {
  if (value == null) return null;
  if (value is bool) return value;
  if (value is String) {
    final lower = value.toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0') return false;
    return null;
  }
  if (value is num) return value != 0;
  return null;
}

String _synthesizeToolDetailsFromToolCalls(List<Map> calls) {
  return renderSemanticMessageBlocks(_semanticToolBlocksFromToolCalls(calls))
      .trim();
}

List<SemanticMessageBlock> _semanticToolBlocksFromToolCalls(List<Map> calls) {
  final blocks = <SemanticMessageBlock>[];
  for (final rawCall in calls) {
    final call = Map<String, dynamic>.from(rawCall);
    final function = call['function'];
    final name =
        (function is Map ? function['name'] : call['name'])?.toString() ??
        'tool';
    final id =
        (call['id']?.toString() ??
        'call_${DateTime.now().millisecondsSinceEpoch}');
    final done = _safeBool(call['done']) ?? true;
    final argsRaw = function is Map ? function['arguments'] : call['arguments'];
    final resRaw =
        call['result'] ??
        call['output'] ??
        (function is Map ? function['result'] : null);
    blocks.add(
      SemanticDetailsBlock.toolCall(
        id: id,
        name: name,
        arguments: argsRaw,
        done: done,
        result: resRaw,
      ),
    );
  }
  return blocks;
}

String _synthesizeToolDetailsFromToolCallsWithResults(
  List<Map> calls,
  List<Map> results,
) {
  return renderSemanticMessageBlocks(
    _semanticToolBlocksFromToolCallsWithResults(calls, results),
  ).trim();
}

List<SemanticMessageBlock> _semanticToolBlocksFromToolCallsWithResults(
  List<Map> calls,
  List<Map> results,
) {
  final blocks = <SemanticMessageBlock>[];
  final resultsMap = <String, Map<String, dynamic>>{};
  for (final rawResult in results) {
    final result = Map<String, dynamic>.from(rawResult);
    final id = result['tool_call_id']?.toString();
    if (id != null) {
      resultsMap[id] = result;
    }
  }

  for (final rawCall in calls) {
    final call = Map<String, dynamic>.from(rawCall);
    final function = call['function'];
    final name =
        (function is Map ? function['name'] : call['name'])?.toString() ??
        'tool';
    final id =
        (call['id']?.toString() ??
        'call_${DateTime.now().millisecondsSinceEpoch}');
    final argsRaw = function is Map ? function['arguments'] : call['arguments'];
    final resultEntry = resultsMap[id];
    final resRaw = resultEntry != null ? resultEntry['content'] : null;
    final filesRaw = resultEntry != null ? resultEntry['files'] : null;
    final embedsRaw = resultEntry != null ? resultEntry['embeds'] : null;

    blocks.add(
      SemanticDetailsBlock.toolCall(
        id: id,
        name: name,
        arguments: argsRaw,
        done: resultEntry != null,
        result: resRaw,
        files: filesRaw,
        embeds: embedsRaw,
      ),
    );
  }

  return blocks;
}

String _synthesizeToolDetailsFromContentArray(List<dynamic> content) {
  final blocks = <SemanticMessageBlock>[];
  for (final item in content) {
    if (item is! Map) continue;
    final type = item['type']?.toString();
    if (type == null) continue;
    if (type == 'tool_calls') {
      final calls = <Map<String, dynamic>>[];
      if (item['content'] is List) {
        for (final entry in item['content'] as List) {
          if (entry is Map) {
            calls.add(Map<String, dynamic>.from(entry));
          }
        }
      }

      final results = <Map<String, dynamic>>[];
      if (item['results'] is List) {
        for (final entry in item['results'] as List) {
          if (entry is Map) {
            results.add(Map<String, dynamic>.from(entry));
          }
        }
      }
      blocks.addAll(
        _semanticToolBlocksFromToolCallsWithResults(calls, results),
      );
      continue;
    }

    if (type == 'tool_call' || type == 'function_call') {
      final name = (item['name'] ?? item['tool'] ?? 'tool').toString();
      final id =
          (item['id']?.toString() ??
          'call_${DateTime.now().millisecondsSinceEpoch}');
      final argsRaw = item['arguments'] ?? item['args'];
      final resStr = item['result'] ?? item['output'] ?? item['response'];
      blocks.add(
        SemanticDetailsBlock.toolCall(
          id: id,
          name: name,
          arguments: argsRaw,
          done: resStr != null,
          result: resStr,
          embeds: item['embeds'],
        ),
      );
    }
  }
  return renderSemanticMessageBlocks(blocks).trim();
}

Conversation parseFullConversationModel(Object? payload) {
  return Conversation.fromJson(
    parseFullConversation(_coerceConversationMap(payload)),
  );
}

List<Conversation> parseConversationSummaryModels(
  Map<String, dynamic> payload,
) {
  final pinned = _coerceConversationCollection(payload['pinned']);
  final archived = _coerceConversationCollection(payload['archived']);
  final regular = _coerceConversationCollection(payload['regular']);

  final summaries = <Map<String, dynamic>>[];
  final pinnedIds = <String>{};
  final archivedIds = <String>{};

  for (final entry in pinned) {
    final summary = parseConversationSummary(entry);
    summary['pinned'] = true;
    summaries.add(summary);
    pinnedIds.add(summary['id'] as String);
  }

  for (final entry in archived) {
    final summary = parseConversationSummary(entry);
    summary['archived'] = true;
    summaries.add(summary);
    archivedIds.add(summary['id'] as String);
  }

  for (final entry in regular) {
    final summary = parseConversationSummary(entry);
    final id = summary['id'] as String;
    if (pinnedIds.contains(id) || archivedIds.contains(id)) {
      continue;
    }
    summaries.add(summary);
  }

  return summaries.map(Conversation.fromJson).toList(growable: false);
}

List<Conversation> parseFolderSummaryModels(Map<String, dynamic> payload) {
  final chats = _coerceConversationCollection(
    payload['chats'] ?? payload['regular'],
  );
  return chats
      .map(parseConversationSummary)
      .map(Conversation.fromJson)
      .toList(growable: false);
}

Conversation parseFullConversationModelWorker(Object? payload) {
  final raw =
      payload is Map<String, dynamic> && payload.containsKey('conversation')
      ? payload['conversation']
      : payload;
  return parseFullConversationModel(raw);
}

List<Conversation> parseConversationSummaryModelsWorker(
  Map<String, dynamic> payload,
) {
  return parseConversationSummaryModels(payload);
}

List<Conversation> parseFolderSummaryModelsWorker(
  Map<String, dynamic> payload,
) {
  return parseFolderSummaryModels(payload);
}

List<Map<String, dynamic>> parseConversationSummariesWorker(
  Map<String, dynamic> payload,
) {
  return parseConversationSummaryModels(payload)
      .map((conversation) => conversation.toJson())
      .toList(growable: false);
}

Map<String, dynamic> parseFullConversationWorker(Map<String, dynamic> payload) {
  return parseFullConversationModelWorker(payload).toJson();
}

/// Worker function for parsing folder conversation summaries in a background
/// isolate. Takes a list of raw chat data and returns parsed summaries.
List<Map<String, dynamic>> parseFolderSummariesWorker(
  Map<String, dynamic> payload,
) {
  return parseFolderSummaryModels(payload)
      .map((conversation) => conversation.toJson())
      .toList(growable: false);
}

Map<String, dynamic> _coerceConversationMap(Object? raw) {
  if (raw is Uint8List) {
    return _decodeConversationMapBytes(raw);
  }
  if (raw is List<int>) {
    return _decodeConversationMapBytes(Uint8List.fromList(raw));
  }
  if (raw is String && raw.isNotEmpty) {
    try {
      return _coerceConversationMap(jsonDecode(raw));
    } catch (_) {
      return <String, dynamic>{};
    }
  }
  if (raw is Map<String, dynamic>) {
    return raw;
  }
  if (raw is Map) {
    return _coerceJsonMap(raw);
  }
  return <String, dynamic>{};
}

Map<String, dynamic> _decodeConversationMapBytes(Uint8List bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map) {
      return _coerceJsonMap(decoded);
    }
  } catch (_) {}
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _coerceConversationCollection(dynamic raw) {
  if (raw == null) {
    return const [];
  }
  if (raw is Uint8List) {
    return _decodeConversationCollectionBytes(raw);
  }
  if (raw is String && raw.isNotEmpty) {
    try {
      return _coerceConversationCollection(jsonDecode(raw));
    } catch (_) {
      return const [];
    }
  }
  if (raw is List) {
    if (raw.isEmpty) {
      return const [];
    }
    if (raw.every((entry) => entry is int)) {
      return _decodeConversationCollectionBytes(
        Uint8List.fromList(raw.cast<int>()),
      );
    }
    if (raw.every((entry) => entry is Uint8List || entry is List<int>)) {
      final merged = <Map<String, dynamic>>[];
      for (final page in raw) {
        merged.addAll(_coerceConversationCollection(page));
      }
      return merged;
    }
    return raw.whereType<Map>().map(_coerceJsonMap).toList(growable: false);
  }
  if (raw is Map) {
    final list =
        raw['conversations'] ??
        raw['items'] ??
        raw['results'] ??
        raw['messages'] ??
        raw['chats'];
    if (list is List) {
      return _coerceConversationCollection(list);
    }
  }
  return const [];
}

List<Map<String, dynamic>> _decodeConversationCollectionBytes(Uint8List bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    return _coerceConversationCollection(decoded);
  } catch (_) {
    return const [];
  }
}
