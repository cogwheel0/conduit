import 'package:freezed_annotation/freezed_annotation.dart';

// Freezed applies JsonKey to constructor parameters which triggers
// invalid_annotation_target; suppress it for this data model file.
// ignore_for_file: invalid_annotation_target

import 'package:conduit_core/models/answer_failure.dart';

export 'package:conduit_core/models/answer_failure.dart';

part 'chat_message.freezed.dart';
part 'chat_message.g.dart';

@freezed
sealed class ChatMessage with _$ChatMessage {
  const factory ChatMessage({
    required String id,
    required String role, // 'user', 'assistant', 'system'
    required String content,
    required DateTime timestamp,
    String? model,
    @Default(false) bool isStreaming,
    List<String>? attachmentIds,
    List<Map<String, dynamic>>? files, // For generated images
    /// OR-aligned structured output items from the backend middleware.
    /// Each item has a `type` (message, reasoning, code_interpreter, etc.).
    List<Map<String, dynamic>>? output,

    /// Rich UI embed objects attached to this message.
    List<Map<String, dynamic>>? embeds,
    Map<String, dynamic>? metadata,
    @JsonKey(toJson: _statusHistoryToJson)
    @Default(<ChatStatusUpdate>[])
    List<ChatStatusUpdate> statusHistory,
    @Default(<String>[]) List<String> followUps,
    @JsonKey(toJson: _codeExecutionsToJson)
    @Default(<ChatCodeExecution>[])
    List<ChatCodeExecution> codeExecutions,
    @JsonKey(
      name: 'sources',
      fromJson: _sourceRefsFromJson,
      toJson: _sourceRefsToJson,
    )
    @Default(<ChatSourceReference>[])
    List<ChatSourceReference> sources,
    Map<String, dynamic>? usage,
    // Previous generated versions of this assistant message (OpenWebUI-style)
    // Parsed from sibling messages in OpenWebUI history
    @JsonKey(fromJson: _versionsFromJson, toJson: _versionsToJson)
    @Default(<ChatMessageVersion>[])
    List<ChatMessageVersion> versions,
    // Error information from OpenWebUI (stored separately from content)
    @JsonKey(
      fromJson: chatMessageErrorFromJson,
      toJson: _chatMessageErrorToJson,
    )
    ChatMessageError? error,

    /// Open WebUI's summary of the messages before this one, set when the
    /// chat was compacted here (its `contextSummary`): the next request
    /// sends it in place of them.
    String? contextSummary,

    /// Set on a message Open WebUI's server wrote into the chat itself (its
    /// `meta.internal`), to its kind: `subagent`, `timer`, `message` or
    /// `process` ([ServerWrittenKind]). Read from the stored message each
    /// time it is parsed, never written back.
    String? serverWritten,

    /// On a sub-agent's report the server wrote, the chat each report's
    /// delegation ran in (its `meta`: `delegation_id` to `subagent_chat_id`,
    /// or the lists of a merged message). What a report's record is told
    /// apart by from text a model wrote. Read from the
    /// stored message each time it is parsed, never written back.
    Map<String, String>? serverWrittenChats,

    /// On a command's result the server wrote, the process of each command
    /// it reports (its `meta`: `process_id`, or `process_ids` of a merged
    /// message). What a result's header is told apart by from a line its
    /// output printed. Read from the stored message each time it is parsed,
    /// never written back.
    List<String>? serverWrittenProcesses,

    /// The stored message has no time: [timestamp] is when it was read. Read
    /// each time it is parsed, never written back.
    @Default(false) bool timeUnknown,

    /// When Open WebUI's server finished this answer (its `meta`:
    /// `response_ended_at`). Read each time it is parsed, never written back.
    DateTime? answerEndedAt,
  }) = _ChatMessage;

  factory ChatMessage.fromJson(Map<String, dynamic> json) =>
      _$ChatMessageFromJson(json);
}

bool assistantMessageResponseCompleted(ChatMessage message) {
  if (message.role != 'assistant') {
    return false;
  }
  if (!message.isStreaming) {
    return true;
  }
  return message.metadata?['responseDone'] == true;
}

/// How a request Open WebUI (0.13.4 and later) relayed to one of the user's
/// devices through Tether failed.
enum TetherRelayFailure {
  /// The relay broke after the request went out (`tether_interrupted`): the
  /// operation may have completed, so it must not be repeated blindly.
  interrupted,

  /// The device is offline, or no longer offers the connection (503).
  unavailable,

  /// The device is running as many relayed operations as it allows (429).
  busy,
}

/// The key of [ChatMessageError.relay] in a message's `error` map, beside
/// Open WebUI's own `content`.
const String kTetherRelayErrorKey = 'tetherRelay';

/// The key in an answer's `metadata` that records its request went to a
/// model one of the user's devices offers, written on the answer when the
/// request is made and kept with it in the local store. Whatever path the
/// answer's failure arrives by, it is read with this.
const String kCompletionViaTetherKey = 'completionViaTether';

/// Error information for a chat message, matching OpenWebUI's error format.
/// OpenWebUI stores errors as `{ error: { content: "..." } }` on messages.
@freezed
abstract class ChatMessageError with _$ChatMessageError {
  const ChatMessageError._();

  const factory ChatMessageError({
    /// The error message content
    @JsonKey(fromJson: _nullableString) String? content,

    /// A failed relay to one of the user's Tether devices, decided where the
    /// failure arrived; null for any other failure.
    @JsonKey(
      name: kTetherRelayErrorKey,
      fromJson: tetherRelayFailureFromJson,
      includeIfNull: false,
    )
    TetherRelayFailure? relay,

    /// Why the answer failed, decided where the failure arrived; null for an
    /// answer from before Conduit kept it, or an error only [content] tells.
    @JsonKey(
      name: kAnswerFailureKey,
      fromJson: AnswerFailure.fromJson,
      toJson: _answerFailureToJson,
      includeIfNull: false,
    )
    AnswerFailure? failure,
  }) = _ChatMessageError;

  factory ChatMessageError.fromJson(Map<String, dynamic> json) =>
      _$ChatMessageErrorFromJson(json);

  /// Whether the failed turn may have done its work all the same: nothing
  /// offers to send it again. The one answer for a card and the footer alike.
  bool get turnMayHaveRun => failure?.known == AnswerErrorCode.hermesUnsure;
}

Map<String, dynamic>? _answerFailureToJson(AnswerFailure? failure) =>
    failure?.toJson();

/// The [TetherRelayFailure] stored as [value], or null for none or one this
/// version does not know.
TetherRelayFailure? tetherRelayFailureFromJson(Object? value) =>
    TetherRelayFailure.values.where((it) => it.name == value).firstOrNull;

/// Parse ChatMessageError from various OpenWebUI formats.
ChatMessageError? chatMessageErrorFromJson(dynamic value) {
  if (value == null) return null;

  // Legacy format: error === true means content IS the error
  if (value == true) {
    return const ChatMessageError(content: null);
  }

  if (value is String && value.isNotEmpty) {
    return ChatMessageError(content: value);
  }

  if (value is Map) {
    final relay = tetherRelayFailureFromJson(value[kTetherRelayErrorKey]);
    // A failed relay is the exact reason, and has its own advice.
    final failure = relay == null
        ? AnswerFailure.fromJson(value[kAnswerFailureKey])
        : null;

    // Most common: { content: "error message" }
    final content = value['content'];
    if (content is String && content.isNotEmpty) {
      return ChatMessageError(content: content, relay: relay, failure: failure);
    }

    // Alternative: { message: "error message" }
    final message = value['message'];
    if (message is String && message.isNotEmpty) {
      return ChatMessageError(content: message, relay: relay, failure: failure);
    }

    // Nested error: { error: { message: "..." } }
    final nestedError = value['error'];
    if (nestedError is Map) {
      final nestedMessage = nestedError['message'];
      if (nestedMessage is String && nestedMessage.isNotEmpty) {
        return ChatMessageError(
          content: nestedMessage,
          relay: relay,
          failure: failure,
        );
      }
    }

    // FastAPI detail format: { detail: "..." }
    final detail = value['detail'];
    if (detail is String && detail.isNotEmpty) {
      return ChatMessageError(content: detail, relay: relay, failure: failure);
    }

    // If it's a map but we couldn't extract content, still return an error
    // to indicate there was an error (matches legacy error === true behavior)
    return ChatMessageError(content: null, relay: relay, failure: failure);
  }

  return null;
}

/// Convert ChatMessageError to OpenWebUI format for persistence.
Map<String, dynamic>? _chatMessageErrorToJson(ChatMessageError? error) {
  if (error == null) return null;
  final relay = error.relay;
  return {
    // Legacy format - just return true to indicate error
    // But OpenWebUI expects a map, so return empty content
    'content': error.content ?? '',
    kTetherRelayErrorKey: ?relay?.name,
    kAnswerFailureKey: ?error.failure?.toJson(),
  };
}

@freezed
abstract class ChatMessageVersion with _$ChatMessageVersion {
  const factory ChatMessageVersion({
    required String id,
    required String content,
    required DateTime timestamp,
    String? model,
    String? modelName,
    List<Map<String, dynamic>>? files,
    List<Map<String, dynamic>>? output,
    List<Map<String, dynamic>>? embeds,
    @JsonKey(
      name: 'sources',
      fromJson: _sourceRefsFromJson,
      toJson: _sourceRefsToJson,
    )
    @Default(<ChatSourceReference>[])
    List<ChatSourceReference> sources,
    @Default(<String>[]) List<String> followUps,
    @JsonKey(toJson: _codeExecutionsToJson)
    @Default(<ChatCodeExecution>[])
    List<ChatCodeExecution> codeExecutions,
    Map<String, dynamic>? usage,
    // Error information preserved from the original message
    @JsonKey(
      fromJson: chatMessageErrorFromJson,
      toJson: _chatMessageErrorToJson,
    )
    ChatMessageError? error,

    /// Which model slot of a multi-model turn produced this alternative. Null
    /// when the stored message carries no `modelIdx`.
    @JsonKey(fromJson: _safeInt) int? modelIdx,

    /// Open WebUI's merged-response object (`{status, content}`) stored on
    /// this alternative, verbatim.
    @JsonKey(fromJson: _safeJsonMap) Map<String, dynamic>? merged,

    /// How this device asked for the answer: its message's
    /// `metadata['transport']`. Of a stored answer, only that it came over a
    /// Direct connection, as its own message says; a version is never stored
    /// with it.
    @JsonKey(includeToJson: false) String? transport,
  }) = _ChatMessageVersion;

  factory ChatMessageVersion.fromJson(Map<String, dynamic> json) =>
      _$ChatMessageVersionFromJson(json);
}

@freezed
abstract class ChatStatusUpdate with _$ChatStatusUpdate {
  const factory ChatStatusUpdate({
    String? action,
    String? description,
    @JsonKey(fromJson: _safeBool) bool? done,
    @JsonKey(fromJson: _safeBool) bool? hidden,
    @JsonKey(fromJson: _safeInt) int? count,
    String? query,
    @JsonKey(fromJson: _safeStringList, toJson: _stringListToJson)
    @Default(<String>[])
    List<String> queries,
    @JsonKey(fromJson: _safeStringList, toJson: _stringListToJson)
    @Default(<String>[])
    List<String> urls,
    @JsonKey(fromJson: _statusItemsFromJson, toJson: _statusItemsToJson)
    @Default(<ChatStatusItem>[])
    List<ChatStatusItem> items,
    @JsonKey(
      name: 'timestamp',
      fromJson: _timestampFromJson,
      toJson: _timestampToJson,
    )
    DateTime? occurredAt,
  }) = _ChatStatusUpdate;

  factory ChatStatusUpdate.fromJson(Map<String, dynamic> json) =>
      _$ChatStatusUpdateFromJson(json);
}

@freezed
abstract class ChatStatusItem with _$ChatStatusItem {
  const factory ChatStatusItem({
    String? title,
    String? link,
    String? snippet,
    @JsonKey(unknownEnumValue: JsonKey.nullForUndefinedEnumValue)
    ChatStatusItemPresentation? presentation,
    Map<String, dynamic>? metadata,
  }) = _ChatStatusItem;

  factory ChatStatusItem.fromJson(Map<String, dynamic> json) =>
      _$ChatStatusItemFromJson(json);
}

enum ChatStatusItemPresentation { detail }

@freezed
abstract class ChatCodeExecution with _$ChatCodeExecution {
  const factory ChatCodeExecution({
    @JsonKey(fromJson: _requiredString) required String id,
    @JsonKey(fromJson: _nullableString) String? name,
    @JsonKey(fromJson: _nullableString) String? language,
    @JsonKey(fromJson: _nullableString) String? code,
    @JsonKey(
      fromJson: _safeCodeExecutionResult,
      toJson: _codeExecutionResultToJson,
    )
    ChatCodeExecutionResult? result,
    @JsonKey(fromJson: _safeJsonMap) Map<String, dynamic>? metadata,
  }) = _ChatCodeExecution;

  factory ChatCodeExecution.fromJson(Map<String, dynamic> json) =>
      _$ChatCodeExecutionFromJson(json);
}

@freezed
abstract class ChatCodeExecutionResult with _$ChatCodeExecutionResult {
  const factory ChatCodeExecutionResult({
    @JsonKey(fromJson: _nullableString) String? output,
    @JsonKey(fromJson: _nullableString) String? error,
    @JsonKey(fromJson: _executionFilesFromJson, toJson: _executionFilesToJson)
    @Default(<ChatExecutionFile>[])
    List<ChatExecutionFile> files,
    @JsonKey(fromJson: _safeJsonMap) Map<String, dynamic>? metadata,
  }) = _ChatCodeExecutionResult;

  factory ChatCodeExecutionResult.fromJson(Map<String, dynamic> json) =>
      _$ChatCodeExecutionResultFromJson(json);
}

@freezed
abstract class ChatExecutionFile with _$ChatExecutionFile {
  const factory ChatExecutionFile({
    @JsonKey(fromJson: _nullableString) String? name,
    @JsonKey(fromJson: _nullableString) String? url,
    @JsonKey(fromJson: _safeJsonMap) Map<String, dynamic>? metadata,
  }) = _ChatExecutionFile;

  factory ChatExecutionFile.fromJson(Map<String, dynamic> json) =>
      _$ChatExecutionFileFromJson(json);
}

@freezed
abstract class ChatSourceReference with _$ChatSourceReference {
  const factory ChatSourceReference({
    @JsonKey(fromJson: _nullableString) String? id,
    @JsonKey(fromJson: _nullableString) String? title,
    @JsonKey(fromJson: _nullableString) String? url,
    @JsonKey(fromJson: _nullableString) String? snippet,
    @JsonKey(fromJson: _nullableString) String? type,
    @JsonKey(fromJson: _safeJsonMap) Map<String, dynamic>? metadata,

    /// The number an inline citation names this source by, as Open WebUI
    /// saved it (`citation_ids`, from 0.13.5): numbers run across the whole
    /// chat, so they need not match the source's place in the list. Null
    /// when the server saved none; the source's place then numbers it.
    @JsonKey(fromJson: _safeInt, includeIfNull: false) int? citationNumber,
  }) = _ChatSourceReference;

  factory ChatSourceReference.fromJson(Map<String, dynamic> json) =>
      _$ChatSourceReferenceFromJson(json);
}

List<String> _safeStringList(dynamic value) {
  if (value is List) {
    return value
        .whereType<dynamic>()
        .map((e) => e?.toString().trim() ?? '')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }
  if (value is String && value.isNotEmpty) {
    return [value];
  }
  return const [];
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

/// Safely parse an integer from various formats (int, double, String).
int? _safeInt(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is double) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

List<String> _stringListToJson(List<String> value) =>
    List<String>.from(value, growable: false);

/// Parse ChatMessageVersion list from JSON.
List<ChatMessageVersion> _versionsFromJson(dynamic value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((item) {
          try {
            final Map<String, dynamic> versionMap = {};
            item.forEach((key, v) {
              versionMap[key.toString()] = v;
            });
            return ChatMessageVersion.fromJson(versionMap);
          } catch (e) {
            // Skip invalid entries
            return null;
          }
        })
        .where((item) => item != null)
        .cast<ChatMessageVersion>()
        .toList(growable: false);
  }
  return const [];
}

/// Convert ChatMessageVersion list to JSON.
List<Map<String, dynamic>> _versionsToJson(List<ChatMessageVersion> versions) {
  return versions.map((v) => v.toJson()).toList(growable: false);
}

List<Map<String, dynamic>> _statusHistoryToJson(
  List<ChatStatusUpdate> statusHistory,
) {
  return statusHistory
      .map((statusUpdate) => statusUpdate.toJson())
      .toList(growable: false);
}

List<Map<String, dynamic>> _codeExecutionsToJson(
  List<ChatCodeExecution> codeExecutions,
) {
  return codeExecutions
      .map((codeExecution) => codeExecution.toJson())
      .toList(growable: false);
}

Map<String, dynamic>? _codeExecutionResultToJson(
  ChatCodeExecutionResult? result,
) {
  return result?.toJson();
}

List<ChatStatusItem> _statusItemsFromJson(dynamic value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((item) {
          try {
            // Convert Map to Map<String, dynamic> safely
            final Map<String, dynamic> itemMap = {};
            item.forEach((key, v) {
              itemMap[key.toString()] = v;
            });
            return ChatStatusItem.fromJson(itemMap);
          } catch (e) {
            // Skip invalid entries
            return null;
          }
        })
        .where((item) => item != null)
        .cast<ChatStatusItem>()
        .toList(growable: false);
  }
  return const [];
}

List<Map<String, dynamic>> _statusItemsToJson(List<ChatStatusItem> value) {
  return value.map((item) => item.toJson()).toList(growable: false);
}

List<ChatExecutionFile> _executionFilesFromJson(dynamic value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((item) {
          try {
            // Convert Map to Map<String, dynamic> safely
            final Map<String, dynamic> fileMap = {};
            item.forEach((key, v) {
              fileMap[key.toString()] = v;
            });
            return ChatExecutionFile.fromJson(fileMap);
          } catch (e) {
            // Skip invalid entries
            return null;
          }
        })
        .where((item) => item != null)
        .cast<ChatExecutionFile>()
        .toList(growable: false);
  }
  return const [];
}

List<Map<String, dynamic>> _executionFilesToJson(
  List<ChatExecutionFile> files,
) {
  return files.map((file) => file.toJson()).toList(growable: false);
}

List<ChatSourceReference> _sourceRefsFromJson(dynamic value) {
  if (value is List) {
    return value
        .whereType<Map>()
        .map((item) {
          try {
            // Convert Map to Map<String, dynamic> safely
            final Map<String, dynamic> refMap = {};
            item.forEach((key, v) {
              refMap[key.toString()] = v;
            });
            return ChatSourceReference.fromJson(refMap);
          } catch (e) {
            // Skip invalid entries
            return null;
          }
        })
        .where((item) => item != null)
        .cast<ChatSourceReference>()
        .toList(growable: false);
  }
  return const [];
}

List<Map<String, dynamic>> _sourceRefsToJson(
  List<ChatSourceReference> references,
) {
  return references.map((ref) => ref.toJson()).toList(growable: false);
}

DateTime? _timestampFromJson(dynamic value) {
  if (value == null) return null;
  if (value is DateTime) return value;
  if (value is int) {
    // Heuristics: treat seconds vs milliseconds
    final isSeconds = value < 1000000000000;
    final millis = isSeconds ? value * 1000 : value;
    return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal();
  }
  if (value is double) {
    final millis = value < 1000000000 ? (value * 1000).toInt() : value.toInt();
    return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal();
  }
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value)?.toLocal();
  }
  return null;
}

String? _timestampToJson(DateTime? value) => value?.toIso8601String();

String _requiredString(dynamic value, {String fallback = ''}) {
  if (value == null) return fallback;
  final str = value.toString();
  return str.isEmpty ? fallback : str;
}

String? _nullableString(dynamic value) {
  if (value == null) return null;
  final str = value.toString();
  return str.isEmpty ? null : str;
}

/// Safely parse a `Map<String, dynamic>` from various formats.
/// Returns null if the value cannot be converted to a valid map or is empty.
Map<String, dynamic>? _safeJsonMap(dynamic value) {
  if (value == null) return null;
  if (value is Map<String, dynamic>) {
    return value.isEmpty ? null : value;
  }
  if (value is Map) {
    final result = <String, dynamic>{};
    value.forEach((key, v) {
      result[key.toString()] = v;
    });
    return result.isEmpty ? null : result;
  }
  return null;
}

/// Safely parse a ChatCodeExecutionResult from various formats.
/// Returns null if the value cannot be converted to a valid result.
ChatCodeExecutionResult? _safeCodeExecutionResult(dynamic value) {
  if (value == null) return null;
  if (value is Map<String, dynamic>) {
    try {
      return ChatCodeExecutionResult.fromJson(value);
    } catch (_) {
      return null;
    }
  }
  if (value is Map) {
    try {
      final map = <String, dynamic>{};
      value.forEach((key, v) {
        map[key.toString()] = v;
      });
      return ChatCodeExecutionResult.fromJson(map);
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// The name of the model that wrote [message], where it carries one: as this app
/// writes it, or as a server did.
String? messageModelName(ChatMessage message) {
  for (final key in const ['modelName', 'model_name']) {
    final name = message.metadata?[key]?.toString().trim() ?? '';
    if (name.isNotEmpty) return name;
  }
  return null;
}
