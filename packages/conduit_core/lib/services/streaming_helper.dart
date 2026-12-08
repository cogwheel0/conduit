import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:meta/meta.dart';
import 'package:html_unescape/html_unescape.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart'
    show openWebUiConfirmationText;

import 'package:conduit_core/providers/app_providers.dart' show isTemporaryChat;

import 'package:conduit_core/services/socket_service.dart';

import 'package:conduit_markdown/conduit_markdown.dart';

import 'package:conduit_core/services/chat_completion_transport.dart';

import 'package:conduit_core/features/chat/utils/file_utils.dart'
    show inferFileTypeFromUrl;
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/utils/openwebui_source_parser.dart';

import 'package:conduit_core/services/openwebui_response_stream.dart';
import 'package:conduit_core/services/openwebui_outlet.dart';
import 'package:conduit_core/services/openwebui_stream_parser.dart';

import 'package:conduit_core/services/performance_profiler.dart';

import 'package:conduit_core/services/semantic_message_builder.dart';

import 'package:conduit_core/services/streaming_response_controller.dart';

import 'package:conduit_core/services/api_service.dart';

import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';

import 'package:conduit_core/services/worker_manager.dart';

// Keep local verbosity toggle for socket logs
const bool kSocketVerboseLogging = false;

/// How long a streaming chat's socket must stay quiet before the chat is
/// polled for a missed `done`. Each poll that finds the reply still streaming
/// doubles the wait, up to [_quietRecoveryMaxDelay]; any socket event for the
/// reply starts the wait over.
const Duration _quietRecoveryDelay = Duration(seconds: 10);
const Duration _quietRecoveryMaxDelay = Duration(seconds: 60);

/// How far apart recovery polls are, with no backoff, once the server has
/// said the reply is over (a terminal `finish_reason`, or `chat:active`
/// false) but `done` has not come.
const Duration _endedRecoveryDelay = Duration(seconds: 2);

/// How many polls in a row must find the same unfinished reply before an
/// ended reply is finished from what it already shows.
const int _stableNonTerminalRecoveryLimit = 3;

final _plainContentUnescape = HtmlUnescape();

// Consumes only the wrapper's own trailing newline: the broader `\s*` used
// by comparable-body stripping (see semantic_details.dart) would eat
// whitespace belonging to the answer, such as the indentation of a leading
// indented code block. That is why this deliberately does NOT share
// stripRenderedSemanticDetails.
final _plainWrapperDetailsPattern = RegExp(
  r'''<details\b(?=[^>]*\btype\s*=\s*["'](?:reasoning|tool_calls|code_interpreter|openai_builtin_tool)["'])[\s\S]*?</details>\n?''',
);

/// Append-only text storage for transport streams.
///
/// Socket events arrive much more frequently than visible UI commits. Keeping
/// the aggregate in a [StringBuffer] prevents a fresh cumulative [String] from
/// being allocated for every delta; a snapshot is materialized only when a
/// branch actually needs the whole value.
class _StreamingTextAccumulator {
  _StreamingTextAccumulator([String initialValue = ''])
    : _buffer = StringBuffer(initialValue),
      _snapshot = initialValue;

  StringBuffer _buffer;
  String? _snapshot;
  int _materializationCount = 0;

  int get length => _buffer.length;
  bool get isEmpty => _buffer.isEmpty;

  String get value {
    final snapshot = _snapshot;
    if (snapshot != null) {
      return snapshot;
    }
    _materializationCount += 1;
    return _snapshot = _buffer.toString();
  }

  void append(String value) {
    if (value.isEmpty) return;
    _buffer.write(value);
    _snapshot = null;
  }

  void replace(String value) {
    _buffer = StringBuffer(value);
    _snapshot = value;
  }
}

@visibleForTesting
Map<String, Object> debugAccumulateStreamingTextForTesting(
  Iterable<String> chunks,
) {
  final accumulator = _StreamingTextAccumulator();
  for (final chunk in chunks) {
    accumulator.append(chunk);
  }
  final value = accumulator.value;
  return <String, Object>{
    'value': value,
    'length': accumulator.length,
    'materializations': accumulator._materializationCount,
  };
}

@visibleForTesting
List<Map<String, dynamic>> debugCollectImageReferencesFromContent(
  String content,
) => _collectImageReferencesWorker(content);

@visibleForTesting
List<Map<String, dynamic>> debugExtractFilesFromResult(dynamic resp) =>
    _extractFilesFromResult(resp);

const Set<String> _explicitImageFileTypes = {'image'};

bool _statusUpdatesEquivalent(
  ChatStatusUpdate previous,
  ChatStatusUpdate next,
) {
  return previous.action == next.action &&
      previous.description == next.description &&
      previous.done == next.done &&
      previous.hidden == next.hidden &&
      previous.count == next.count &&
      previous.query == next.query &&
      const ListEquality<Object?>().equals(previous.queries, next.queries) &&
      const ListEquality<Object?>().equals(previous.urls, next.urls) &&
      const ListEquality<Object?>().equals(previous.items, next.items);
}

bool _statusHistoriesEquivalent(
  List<ChatStatusUpdate> previous,
  List<ChatStatusUpdate> next,
) {
  if (identical(previous, next)) {
    return true;
  }
  if (previous.length != next.length) {
    return false;
  }
  for (var index = 0; index < previous.length; index += 1) {
    if (!_statusUpdatesEquivalent(previous[index], next[index])) {
      return false;
    }
  }
  return true;
}

List<ChatStatusUpdate> mergeStatusHistoryPreservingSettledLocal(
  List<ChatStatusUpdate> local,
  List<ChatStatusUpdate> server,
) {
  final missingSettled = local
      .where((status) => status.done != false)
      .where(
        (localStatus) => !server.any(
          (serverStatus) => _statusUpdatesEquivalent(localStatus, serverStatus),
        ),
      )
      .toList(growable: false);
  return missingSettled.isEmpty
      ? server
      : <ChatStatusUpdate>[...missingSettled, ...server];
}

bool _deepEquals(Object? previous, Object? next) {
  if (identical(previous, next)) {
    return true;
  }
  if (previous is Map && next is Map) {
    if (previous.length != next.length) {
      return false;
    }
    for (final entry in previous.entries) {
      if (!next.containsKey(entry.key) ||
          !_deepEquals(entry.value, next[entry.key])) {
        return false;
      }
    }
    return true;
  }
  if (previous is List && next is List) {
    if (previous.length != next.length) {
      return false;
    }
    for (var index = 0; index < previous.length; index += 1) {
      if (!_deepEquals(previous[index], next[index])) {
        return false;
      }
    }
    return true;
  }
  return previous == next;
}

List<Map<String, dynamic>> _copyJsonMapList(List<Map<String, dynamic>> items) {
  return List<Map<String, dynamic>>.unmodifiable(
    items
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false),
  );
}

List<Map<String, dynamic>> _normalizeJsonMapList(dynamic raw) {
  if (raw is! List) {
    return const <Map<String, dynamic>>[];
  }
  final normalized = <Map<String, dynamic>>[];
  for (final item in raw) {
    final map = _asStringMap(item);
    if (map != null) {
      normalized.add(map);
    }
  }
  return List<Map<String, dynamic>>.unmodifiable(normalized);
}

List<ChatSourceReference> _mergeSourceReferences({
  required List<ChatSourceReference> existing,
  required Iterable<ChatSourceReference> incoming,
}) {
  final merged = [...existing];
  for (final reference in incoming) {
    final refId = reference.id?.trim();
    final refUrl = reference.url?.trim();
    final alreadyPresent = merged.any((source) {
      if (refId != null && refId.isNotEmpty) {
        return source.id == refId;
      }
      if (refUrl != null && refUrl.isNotEmpty) {
        return source.url == refUrl;
      }
      return false;
    });
    if (!alreadyPresent) {
      merged.add(reference);
    }
  }
  return List<ChatSourceReference>.unmodifiable(merged);
}

String _buildStreamingReasoningDetails(
  String reasoningContent, {
  required bool done,
  int duration = 0,
}) {
  final rendered = renderSemanticMessageBlocks([
    SemanticDetailsBlock.reasoning(
      text: reasoningContent,
      done: done,
      duration: '$duration',
    ),
  ]);
  return rendered.isEmpty ? '' : '$rendered\n';
}

/// Whether [text] ends in what may be the start of an HTML entity, such as
/// `&quo` or `&#x2`, that the next snapshot could complete. Ordinary `&`
/// text that cannot become one (`a & b`, `x=1&y=2`) keeps the fast path.
bool _endsInsidePossibleEntity(String text) {
  final tail = text.length > 40 ? text.substring(text.length - 40) : text;
  return _trailingEntityPrefix.hasMatch(tail);
}

final _trailingEntityPrefix = RegExp(
  r'&(?:#[xX]?[0-9A-Fa-f]*|[A-Za-z][A-Za-z0-9]*)?$',
);

/// How often an open reasoning block's collapsed body is re-rendered while it
/// streams.
const Duration _pendingReasoningRefreshInterval = Duration(milliseconds: 500);

/// Result of [_renderRawReasoningEvents]. When the events end inside an
/// unterminated reasoning block, [openPrefix] is the rendered text before that
/// block and [openReasoning] its text so far, so later deltas can keep
/// extending the same block.
typedef _RawReasoningSnapshot = ({
  String content,
  String? openPrefix,
  String? openReasoning,
});

/// Collapses raw reasoning tags inside a terminal content snapshot into
/// rendered reasoning details. Answer text is kept verbatim (snapshot text is
/// never escaped); an unterminated block renders as still thinking. The live
/// snapshot path uses [_renderRawReasoningEvents] with the stream's own
/// splitter so a fragment split at the snapshot boundary is held, not flushed.
@visibleForTesting
String renderRawReasoningTagsInSnapshot(String content) {
  final splitter = StreamingReasoningTagSplitter();
  final events = [...splitter.feed(content), ...splitter.flush()];
  return _renderRawReasoningEvents(
    events,
    insideReasoning: splitter.isInsideReasoning,
  ).content;
}

/// Text events are emitted verbatim; a fragment the splitter still holds is
/// deliberately absent from the result.
_RawReasoningSnapshot _renderRawReasoningEvents(
  List<RawReasoningTagEvent> events, {
  required bool insideReasoning,
}) {
  final buffer = StringBuffer();
  final reasoning = StringBuffer();
  var openBlock = false;
  void closeReasoning({required bool done}) {
    openBlock = false;
    if (done && reasoning.toString().trim().isEmpty) {
      // Mirror the server: a completed block without text is dropped.
      reasoning.clear();
      return;
    }
    final rendered = _buildStreamingReasoningDetails(
      reasoning.toString(),
      done: done,
    );
    final joined = _prependReasoningDetails(buffer.toString(), rendered);
    buffer
      ..clear()
      ..write(joined);
    reasoning.clear();
  }

  for (final event in events) {
    switch (event) {
      case RawReasoningTagText(:final text):
        buffer.write(text);
      case RawReasoningTagReasoning(:final text):
        openBlock = true;
        reasoning.write(text);
      case RawReasoningTagEnd():
        closeReasoning(done: true);
    }
  }
  if (openBlock || insideReasoning) {
    final openPrefix = buffer.toString();
    final openReasoning = reasoning.toString();
    closeReasoning(done: false);
    return (
      content: buffer.toString(),
      openPrefix: openPrefix,
      openReasoning: openReasoning,
    );
  }
  return (content: buffer.toString(), openPrefix: null, openReasoning: null);
}

String _prependReasoningDetails(String prefix, String reasoningDetails) {
  if (prefix.isEmpty || prefix.endsWith('\n')) {
    return '$prefix$reasoningDetails';
  }
  return '$prefix\n$reasoningDetails';
}

List<Map<String, dynamic>> _collectImageReferencesWorker(String content) {
  final collected = <Map<String, dynamic>>[];
  if (content.isEmpty) {
    return collected;
  }

  if (content.contains('<details') && content.contains('</details>')) {
    final parsed = ToolCallsParser.parse(content);
    if (parsed != null) {
      for (final entry in parsed.toolCalls) {
        if (entry.files != null && entry.files!.isNotEmpty) {
          collected.addAll(_extractExplicitImageFiles(entry.files));
        }
        if (entry.result != null) {
          collected.addAll(_extractExplicitImageFiles(entry.result));
        }
      }
    }
  }

  return collected;
}

List<Map<String, dynamic>> _extractExplicitImageFiles(dynamic raw) {
  final results = <Map<String, dynamic>>[];
  if (raw == null) {
    return results;
  }

  dynamic value = raw;
  if (value is String) {
    try {
      value = jsonDecode(value);
    } catch (_) {
      return results;
    }
  }

  if (value is List) {
    for (final item in value) {
      results.addAll(_extractExplicitImageFiles(item));
    }
    return results;
  }

  if (value is! Map) {
    return results;
  }

  final map = _asStringMap(value);
  if (map == null) {
    return results;
  }

  final nestedFiles = map['files'];
  if (nestedFiles is List || nestedFiles is String) {
    results.addAll(_extractExplicitImageFiles(nestedFiles));
  }

  final type = map['type']?.toString().toLowerCase().trim();
  final contentType =
      (map['content_type'] ??
              map['contentType'] ??
              map['mime_type'] ??
              map['mimeType'])
          ?.toString()
          .toLowerCase()
          .trim() ??
      '';
  final isImage =
      (type != null && _explicitImageFileTypes.contains(type)) ||
      contentType.startsWith('image/');
  if (!isImage) {
    return results;
  }

  final url = map['url']?.toString();
  final content = map['content']?.toString();
  final rawBase64 = (map['b64_json'] ?? map['b64'])?.toString();
  final base64MimeType = contentType.startsWith('image/')
      ? contentType
      : 'image/png';
  final imageUrl = url?.isNotEmpty == true
      ? url
      : content?.startsWith('data:image/') == true
      ? content
      : rawBase64?.isNotEmpty == true
      ? rawBase64!.startsWith('data:image/')
            ? rawBase64
            : 'data:$base64MimeType;base64,$rawBase64'
      : null;

  if (imageUrl != null && imageUrl.isNotEmpty) {
    results.add({'type': 'image', 'url': imageUrl});
  }

  return results;
}

class ActiveChatStream {
  ActiveChatStream({
    required this.controller,
    required this.socketSubscriptions,
    required this.disposeWatchdog,
    required this.isDisposed,
  });

  final StreamingResponseController? controller;
  final List<void Function()> socketSubscriptions;
  final void Function() disposeWatchdog;
  final bool Function() isDisposed;
}

typedef _ServerMessageSnapshot = ({
  String content,
  List<Map<String, dynamic>>? output,
  List<String> followUps,
  bool isDone,
  String? errorContent,

  /// The failed relay to one of the user's devices the saved error records,
  /// or else its code or words name.
  TetherRelayFailure? errorRelay,

  /// How many errors the stream had written when the read began.
  int errorRevision,
});

class _AssistantServerPatch {
  const _AssistantServerPatch({
    this.content,
    this.followUps,
    this.statusHistory,
    this.sources,
    this.usage,
    this.output,
    this.files,
    this.embeds,
    this.metadata,
    this.mergeMetadata = false,
    this.isStreaming,
    this.error,
    this.clearError = false,
  });

  final String? content;
  final List<String>? followUps;
  final List<ChatStatusUpdate>? statusHistory;
  final List<ChatSourceReference>? sources;
  final Map<String, dynamic>? usage;
  final List<Map<String, dynamic>>? output;
  final List<Map<String, dynamic>>? files;
  final List<Map<String, dynamic>>? embeds;
  final Map<String, dynamic>? metadata;
  final bool mergeMetadata;
  final bool? isStreaming;
  final ChatMessageError? error;
  final bool clearError;
}

/// Helper to handle reconnect recovery asynchronously with proper error handling.
/// Extracted to avoid async callback in Timer which silently drops the Future.
Future<void> _handleReconnectRecovery({
  required bool Function() hasFinished,
  required List<ChatMessage> Function() getMessages,
  required Future<_ServerMessageSnapshot?> Function({
    bool inferDoneFromMissingStreaming,
  })
  pollServerForMessage,
  required bool Function(
    String,
    List<String>, {
    required bool finishIfDone,
    required bool isDone,
    required String source,
    List<Map<String, dynamic>>? output,
    String? errorContent,
    TetherRelayFailure? errorRelay,
    required int errorRevisionAtRead,
  })
  applyServerContent,
  required void Function() syncImages,
}) async {
  try {
    if (hasFinished()) return;

    final msgs = getMessages();
    if (msgs.isEmpty ||
        msgs.last.role != 'assistant' ||
        !msgs.last.isStreaming) {
      return;
    }

    // Open WebUI persists the in-progress assistant with `done: false` and no
    // `isStreaming` key, so a missing flag says nothing about completion.
    // Inferring "done" from it here finished a live stream the moment the app
    // came back to the foreground; only an explicit done marker is terminal.
    final result = await pollServerForMessage(
      inferDoneFromMissingStreaming: false,
    );
    if (hasFinished()) return;

    if (result != null) {
      final applied = applyServerContent(
        result.content,
        result.followUps,
        finishIfDone: true,
        isDone: result.isDone,
        source: 'Reconnect recovery',
        output: result.output,
        errorContent: result.errorContent,
        errorRelay: result.errorRelay,
        errorRevisionAtRead: result.errorRevision,
      );
      if (applied) {
        syncImages();
      }
    }
  } catch (e) {
    // Log error but don't crash - reconnect recovery is best-effort
    DebugLogger.log('Reconnect recovery failed: $e', scope: 'streaming/helper');
  }
}

/// Unified streaming helper for chat send/regenerate flows.
///
/// This attaches WebSocket event handlers and manages background search/image-gen
/// UI updates. It operates via callbacks to avoid tight coupling with provider files
/// for easier reuse and testing.
ActiveChatStream attachUnifiedChunkedStreaming({
  required ChatCompletionSession session,
  required bool webSearchEnabled,
  required String assistantMessageId,
  required String modelId,
  required Map<String, dynamic> modelItem,

  /// The socket session ID for event matching. Null when the socket was
  /// not connected at request time (httpStream fallback).
  String? sessionId,
  required String? activeConversationId,
  required ApiService api,
  ApiAuthSnapshot? chatCompletedAuthSnapshot,
  required SocketService? socketService,
  required WorkerManager workerManager,

  /// Filter IDs for the outlet filter pass in chatCompleted.
  List<String>? filterIds,
  // Message update callbacks
  required void Function(String) appendToLastMessage,
  required void Function(String) bufferLastMessageContent,
  void Function(String)? bufferProgressiveLastMessageContent,
  void Function(String Function())? bufferProgressiveLastMessageSnapshot,
  required void Function(String) replaceLastMessageContent,
  required void Function(ChatMessage Function(ChatMessage))
  updateLastMessageWith,
  required void Function(String messageId, ChatStatusUpdate update)
  appendStatusUpdate,
  required void Function(String messageId, ChatCodeExecution execution)
  upsertCodeExecution,
  required void Function(String messageId, ChatSourceReference reference)
  appendSourceReference,
  required void Function(
    String messageId,
    ChatMessage Function(ChatMessage current),
  )
  updateMessageById,
  void Function(String newTitle)? onChatTitleUpdated,
  void Function()? onChatTagsUpdated,
  void Function(String type, Map<String, dynamic> data)? onTerminalEvent,
  void Function(
    String type,
    Map<String, dynamic> data,
    void Function(dynamic response) acknowledge,
  )?
  onInteractivePrompt,

  /// Asks the user when the server interrupts a stream for a confirmation or
  /// a value, and surfaces server notifications.
  ///
  /// Defaults to declining: with no UI attached the stream must still make
  /// progress, and silently approving a server-initiated prompt is the one
  /// answer that is never safe.
  UiRequestPort uiRequests = const NullUiRequestPort(),

  /// Called when a `chat:active` event is received, indicating a background
  /// task has started (active=true) or completed (active=false).
  void Function(String? chatId, bool active)? onChatActiveChanged,
  // Fired when a foreign server-assigned message_id is bound to the local
  // assistant (notably during socket resume). Lets the caller's poll fallback
  // resolve server messages by the bound id if the socket later dies.
  void Function(String remoteMessageId)? onRemoteMessageBound,
  required void Function() completeStreamingUi,
  required void Function() finishStreaming,
  required List<ChatMessage> Function() getMessages,
  required String? Function() getVisibleStreamingContent,
  void Function()? onObsoleteStreamRetired,

  /// Flushes buffered streaming content into state so
  /// [getMessages] returns up-to-date content. Must be
  /// called before checking content on completion.
  required void Function() flushStreamingBuffer,

  /// Whether the model uses reasoning/thinking (needs longer watchdog window).
  bool modelUsesReasoning = false,

  /// Wall clock for reasoning durations and collapsed-body refresh pacing;
  /// tests pin it.
  @visibleForTesting DateTime Function() clock = DateTime.now,

  /// Whether tools are enabled (needs longer watchdog window).
  bool toolsEnabled = false,

  /// Whether this helper still owns the backend/conversation context that
  /// created it. Unlike UI callbacks, snapshot recovery can issue its own API
  /// fallback, so it must revalidate ownership before crossing that boundary.
  bool Function()? ownsStreamContext,

  /// Pull-through snapshot fetch (CDT-RFC-001 Phase 1): persists the chat via
  /// `upsertServerChat` under the chat lock and returns the assembled
  /// conversation. When null or when it yields null (engine inert), the
  /// legacy direct `api.getConversation` fetch is used instead.
  Future<Conversation?> Function(String chatId)? pullChatSnapshot,

  /// Whether this stream may adopt a server message id other than
  /// [assistantMessageId] (socket resume, where the server names the message).
  /// One answer of a multi-model turn must refuse: its sibling answers share
  /// the chat and the socket session, and adopting one would write a sibling's
  /// text into this answer.
  bool allowForeignMessageBinding = true,

  /// Whether the answer's model is one of the user's devices offers through
  /// Tether, as the request recorded when it was sent.
  bool viaTether = false,
}) {
  // A failure is read here, once, and the answer keeps what it was. A saved
  // error that already records its relay keeps that. [raw] is the error as
  // it arrived, whose code may say what its words do not.
  ChatMessageError answerError(
    String? content, {
    TetherRelayFailure? recorded,
    Object? raw,
  }) => ChatMessageError(
    content: content,
    relay:
        recorded ??
        tetherRelayFailureOf(raw, viaTether: viaTether) ??
        tetherRelayFailureOf(content, viaTether: viaTether),
  );

  // Counts the errors this stream wrote. A read of the server's copy notes it
  // when it starts, and touches the error only if no newer one came since.
  var errorRevision = 0;

  // Track if streaming has been finished to avoid duplicate cleanup
  bool hasFinished = false;
  bool hasCompletedStreamingUi = false;
  bool completionDoneHandled = false;
  bool delayedDoneRecoveryScheduled = false;
  Timer? delayedDoneRecoveryTimer;
  bool postCompletionSnapshotRefreshScheduled = false;
  bool isObsoleteStream = false;
  bool localResourcesDisposed = false;
  bool backgroundExecutionStopped = false;
  bool normalCompletionReleaseInProgress = false;
  Future<void>? chatCompletedSyncFuture;
  int stableNonTerminalTerminalRecoveryCount = 0;
  String? stableNonTerminalTerminalRecoverySignature;
  var currentStreamSessionId = sessionId;
  String? boundRemoteMessageId;
  StreamingResponseController? streamController;
  StreamController<String>? taskSocketIngressController;
  late void Function({required bool abandonStream})
  disposeLocalStreamingResources;
  late void Function(String reason, {String? incomingMessageId})
  retireObsoleteStream;

  bool isTerminalFinishReason(String? finishReason) {
    return finishReason == 'stop' ||
        finishReason == 'length' ||
        finishReason == 'content_filter';
  }

  // Start background execution to keep app alive during streaming (iOS/Android)
  // Uses the assistantMessageId as a unique stream identifier
  final streamId = 'chat-stream-$assistantMessageId';
  Future<void>? backgroundExecutionStartFuture;
  {
    // Fire-and-forget: background execution is best-effort and must not block
    // streaming. The platform test that used to guard this moved into the
    // port -- hosts that cannot be suspended bind a no-op, which is both the
    // same behaviour and what let this file leave the Flutter app.
    backgroundExecutionStartFuture = BackgroundExecutionPort.hostDefault
        .begin([streamId])
        .catchError((Object e) {
          DebugLogger.error(
            'background-start-failed',
            scope: 'streaming/helper',
            error: e,
          );
        });
  }

  String? currentAssistantTargetId() {
    final messages = getMessages();
    for (final message in messages.reversed) {
      if (message.role == 'assistant') {
        return message.id;
      }
    }
    return null;
  }

  int? targetAssistantReverseOrdinal() {
    final messages = getMessages();
    var assistantOrdinal = 0;
    for (final message in messages.reversed) {
      if (message.role != 'assistant') {
        continue;
      }
      if (message.id == assistantMessageId) {
        return assistantOrdinal;
      }
      assistantOrdinal++;
    }
    return null;
  }

  ({ChatMessage? previous, ChatMessage? next}) targetAssistantNeighbors() {
    final messages = getMessages();
    final targetIndex = messages.indexWhere(
      (message) =>
          message.id == assistantMessageId && message.role == 'assistant',
    );
    if (targetIndex == -1) {
      return (previous: null, next: null);
    }

    return (
      previous: targetIndex > 0 ? messages[targetIndex - 1] : null,
      next: targetIndex + 1 < messages.length
          ? messages[targetIndex + 1]
          : null,
    );
  }

  void bindRecoveredRemoteMessageId(
    String? candidateId, {
    required String source,
  }) {
    if (!allowForeignMessageBinding ||
        candidateId == null ||
        candidateId.isEmpty ||
        candidateId == assistantMessageId ||
        boundRemoteMessageId != null) {
      return;
    }
    boundRemoteMessageId = candidateId;
    onRemoteMessageBound?.call(candidateId);
    DebugLogger.log(
      'Binding $source server message $candidateId '
      'to local assistant $assistantMessageId',
      scope: 'streaming/helper',
    );
  }

  List<String> currentServerMessageIds() {
    final ids = <String>[assistantMessageId];
    final remoteMessageId = boundRemoteMessageId;
    if (remoteMessageId != null &&
        remoteMessageId.isNotEmpty &&
        remoteMessageId != assistantMessageId) {
      ids.add(remoteMessageId);
    }
    return ids;
  }

  bool matchesCurrentStreamSession(String? incomingSessionId) {
    if (incomingSessionId == null || incomingSessionId.isEmpty) {
      return true;
    }
    if (currentStreamSessionId == null || currentStreamSessionId!.isEmpty) {
      return true;
    }
    return incomingSessionId == currentStreamSessionId;
  }

  String? extractEventSessionId(Map<String, dynamic> event) {
    String? candidate =
        event['session_id']?.toString() ?? event['sessionId']?.toString();

    final data = event['data'];
    if (candidate == null && data is Map) {
      candidate =
          data['session_id']?.toString() ?? data['sessionId']?.toString();

      final inner = data['data'];
      if (candidate == null && inner is Map) {
        candidate =
            inner['session_id']?.toString() ?? inner['sessionId']?.toString();
      }
    }

    return candidate;
  }

  /// Extracts an id that [SocketService] may deliver at the envelope level OR
  /// nested under `data` / `data.data`. Mirrors the session-id walk above so
  /// chat/message scoping cannot be bypassed by a nested-id event.
  String? extractNestedEventId(
    Map<String, dynamic> event,
    String snakeKey,
    String camelKey,
  ) {
    String? candidate =
        event[snakeKey]?.toString() ?? event[camelKey]?.toString();
    final data = event['data'];
    if (candidate == null && data is Map) {
      candidate = data[snakeKey]?.toString() ?? data[camelKey]?.toString();
      final inner = data['data'];
      if (candidate == null && inner is Map) {
        candidate = inner[snakeKey]?.toString() ?? inner[camelKey]?.toString();
      }
    }
    return candidate;
  }

  String? extractEventMessageId(Map<String, dynamic> event) =>
      extractNestedEventId(event, 'message_id', 'messageId');

  String? extractEventChatId(Map<String, dynamic> event) =>
      extractNestedEventId(event, 'chat_id', 'chatId');

  bool streamHasBeenSuperseded() {
    final currentTargetId = currentAssistantTargetId();
    return currentTargetId != null && currentTargetId != assistantMessageId;
  }

  /// Whether a socket event is about this reply: it names this chat or none,
  /// this stream's session or none, and this message or none. The socket
  /// service hands a handler any event that matches its session alone, so
  /// each of the three is checked. Unlike [resolveTargetMessageIdForStream]
  /// it never binds a message.
  bool socketEventIsForThisReply(Map<String, dynamic> event) {
    final chatId = activeConversationId;
    final eventChatId =
        extractEventChatId(event) ??
        extractNestedEventId(event, 'channel_id', 'channelId');
    if (eventChatId != null &&
        eventChatId.isNotEmpty &&
        chatId != null &&
        chatId.isNotEmpty &&
        eventChatId != chatId) {
      return false;
    }
    if (!matchesCurrentStreamSession(extractEventSessionId(event))) {
      return false;
    }
    final messageId = extractEventMessageId(event);
    return messageId == null ||
        messageId.isEmpty ||
        messageId == assistantMessageId ||
        messageId == boundRemoteMessageId;
  }

  String? resolveTargetMessageIdForStream(
    String? incomingMessageId, {
    required String eventType,
    String? incomingSessionId,
    bool allowBindingForeignMessage = false,
  }) {
    final currentTargetId = currentAssistantTargetId();
    if (currentTargetId == null || currentTargetId != assistantMessageId) {
      return null;
    }

    if (!matchesCurrentStreamSession(incomingSessionId)) {
      DebugLogger.log(
        'Ignoring $eventType for foreign-session message: '
        '${incomingMessageId ?? "<none>"} '
        '(session=${incomingSessionId ?? "<none>"}, '
        'expected=${currentStreamSessionId ?? "<none>"})',
        scope: 'streaming/helper',
      );
      return null;
    }

    if (incomingMessageId == null || incomingMessageId.isEmpty) {
      return currentTargetId;
    }

    if (incomingMessageId == assistantMessageId ||
        incomingMessageId == boundRemoteMessageId) {
      return currentTargetId;
    }

    if (!allowBindingForeignMessage || !allowForeignMessageBinding) {
      final boundMessageId = boundRemoteMessageId;
      DebugLogger.log(
        boundMessageId == null
            ? 'Ignoring $eventType for wrong message: '
                  '$incomingMessageId (expected $assistantMessageId)'
            : 'Ignoring $eventType for unexpected message: '
                  '$incomingMessageId '
                  '(expected $assistantMessageId or $boundMessageId)',
        scope: 'streaming/helper',
      );
      return null;
    }

    if (boundRemoteMessageId == null) {
      boundRemoteMessageId = incomingMessageId;
      onRemoteMessageBound?.call(incomingMessageId);
      DebugLogger.log(
        'Binding $eventType server message $incomingMessageId '
        'to local assistant $assistantMessageId',
        scope: 'streaming/helper',
      );
      return currentTargetId;
    }

    DebugLogger.log(
      'Ignoring $eventType for unexpected message: $incomingMessageId '
      '(bound=${boundRemoteMessageId ?? "<none>"}, '
      'local=$assistantMessageId)',
      scope: 'streaming/helper',
    );
    return null;
  }

  void stopBackgroundExecution() {
    if (backgroundExecutionStopped) {
      return;
    }
    backgroundExecutionStopped = true;
    if (Platform.isIOS || Platform.isAndroid) {
      // Serialize stop after the matching native start settles. Otherwise a
      // fast navigation can stop first and let the late start re-add a stale
      // background lease afterward.
      (backgroundExecutionStartFuture ?? Future<void>.value())
          .then((_) => BackgroundExecutionPort.hostDefault.end([streamId]))
          .catchError((Object e) {
            DebugLogger.error(
              'background-stop-failed',
              scope: 'streaming/helper',
              error: e,
            );
          });
    }
  }

  // Reference to image sync functions - initialized to no-op and reassigned
  // after the real implementation is defined. Must not be `late` to avoid
  // LateInitializationError if callbacks fire early.
  void Function() syncImages = () {};
  void Function() updateImagesFromCurrentContent = () {};

  // Rendered content is HTML-escaped; the plain accumulator must hold the
  // UNESCAPED text, or the next full render escapes it a second time and the
  // user sees literal entities (`&amp;quot;` decoding once to `&quot;`).
  String initialPlainStreamingContent(String content) {
    var plain = content;
    if (plain.contains('<details')) {
      plain = plain.replaceAll(_plainWrapperDetailsPattern, '');
    }
    return plain.contains('&') ? _plainContentUnescape.convert(plain) : plain;
  }

  final renderedStreamingContent = _StreamingTextAccumulator(
    (() {
      final visibleContent = getVisibleStreamingContent();
      if (visibleContent != null) {
        return visibleContent;
      }
      final messages = getMessages();
      if (messages.isEmpty || messages.last.role != 'assistant') {
        return '';
      }
      return messages.last.content;
    })(),
  );
  final plainStreamingContent = _StreamingTextAccumulator(
    initialPlainStreamingContent(renderedStreamingContent.value),
  );
  var renderedFromStructuredOutput = false;
  final structuredOutputProjector = StructuredOutputStreamingProjector();
  // Accumulated Open WebUI `output` items rebuilt from `response:completion`
  // events; a `chat:completion` snapshot always supersedes it.
  var latestResponseOutputItems = _copyJsonMapList(
    getMessages()
            .where((message) => message.id == assistantMessageId)
            .firstOrNull
            ?.output ??
        const [],
  );
  var structuredProjectionIsVisible = false;
  var structuredOutputIsLatest = false;
  final seenStreamingToolCallKeys = <String>{};
  var structuredOutputProfileFinished = false;
  var inReasoningBlock = false;
  DateTime? reasoningStartedAt;
  DateTime? pendingReasoningRenderedAt;
  // Publishes reasoning held back by the refresh window once it ends.
  Timer? pendingReasoningRefreshTimer;
  // Raw `<think>`-style tags reach the plain-text append paths verbatim when
  // the server did not convert them (SSE fallback, pipes, tag-emitting
  // backends). Split them client-side into the same reasoning details the
  // `reasoning_content` delta path renders.
  final rawReasoningTags = StreamingReasoningTagSplitter();
  late final void Function() flushRawReasoningTags;
  late final void Function(String chunk) appendRawSnapshotSuffix;
  // Renders the open reasoning block into the visible content.
  late final void Function() publishPendingReasoning;
  // The raw text of the last content snapshot, kept while the visible content
  // is still exactly what that snapshot produced. Every other visible-content
  // change clears it. A snapshot that extends it then only feeds its new
  // suffix through instead of re-rendering the whole text on every
  // cumulative event (issue #751).
  String? lastRawContentSnapshot;
  // Reasoning blocks the splitter has closed since it was last reset, by
  // deltas and snapshots alike, so a snapshot can tell whether its open block
  // is the same one that was already open.
  var splitterClosedReasoningBlocks = 0;
  var reasoningPrefix = '';
  var reasoningContent = _StreamingTextAccumulator();

  /// Whole seconds since the first reasoning delta, matching the server's
  /// `int(ended_at - started_at)` for the same block.
  int elapsedReasoningSeconds() {
    final startedAt = reasoningStartedAt;
    if (startedAt == null) return 0;
    final elapsed = clock().difference(startedAt).inSeconds;
    return elapsed < 0 ? 0 : elapsed;
  }

  void resetStreamingReasoning() {
    pendingReasoningRefreshTimer?.cancel();
    pendingReasoningRefreshTimer = null;
    inReasoningBlock = false;
    reasoningStartedAt = null;
    reasoningPrefix = '';
    // Use a fresh accumulator so a deferred visible snapshot can safely retain
    // the completed generation until the notifier either realizes or replaces
    // it.
    reasoningContent = _StreamingTextAccumulator();
  }

  void finishStructuredOutputProfile({required bool abandoned}) {
    if (structuredOutputProfileFinished) return;
    structuredOutputProfileFinished = true;
    final metrics = structuredOutputProjector.metrics;
    if (metrics.snapshotCount == 0) return;
    PerformanceProfiler.instance.instant(
      'structured_output_summary',
      scope: 'streaming/helper',
      data: <String, Object?>{
        'abandoned': abandoned,
        'snapshots': metrics.snapshotCount,
        'appends': metrics.appendProjectionCount,
        'replacements': metrics.fullProjectionCount,
        'deferred': metrics.deferredProjectionCount,
        'observedOnly': metrics.observedWithoutProjectionCount,
        'initialReplacements': metrics.initialReplacementCount,
        'forcedReplacements': metrics.forcedReplacementCount,
        'immediateReplacements': metrics.immediateReplacementCount,
        'geometricReplacements': metrics.geometricReplacementCount,
        'replacementCharacters': metrics.fullProjectionCharacterCount,
        'appendCharacters': metrics.appendProjectionPlainCharacterCount,
        'prefixValidations': metrics.prefixValidationCount,
        'prefixCandidateCharacters':
            metrics.prefixValidationCandidateCharacterCount,
        'terminalRenders': metrics.terminalRenderCount,
        'terminalCacheHits': metrics.terminalExactCacheHitCount,
      },
    );
  }

  void syncRenderedStreamingContentFromState() {
    lastRawContentSnapshot = null;
    final visibleContent = getVisibleStreamingContent();
    if (visibleContent != null &&
        visibleContent.isNotEmpty &&
        (renderedStreamingContent.isEmpty ||
            visibleContent.length >= renderedStreamingContent.length)) {
      renderedStreamingContent.replace(visibleContent);
      if (!renderedFromStructuredOutput) {
        plainStreamingContent.replace(
          initialPlainStreamingContent(visibleContent),
        );
      }
      return;
    }
    final messages = getMessages();
    if (messages.isEmpty || messages.last.role != 'assistant') {
      renderedStreamingContent.replace('');
      plainStreamingContent.replace('');
      return;
    }
    renderedStreamingContent.replace(messages.last.content);
    if (!renderedFromStructuredOutput) {
      plainStreamingContent.replace(
        initialPlainStreamingContent(messages.last.content),
      );
    }
  }

  void replaceVisibleAssistantContent(
    String content, {
    bool updateImages = true,
    bool fromStructuredOutput = false,
    String? plainContent,
  }) {
    lastRawContentSnapshot = null;
    resetStreamingReasoning();
    renderedStreamingContent.replace(content);
    renderedFromStructuredOutput = fromStructuredOutput;
    structuredProjectionIsVisible = fromStructuredOutput;
    structuredOutputIsLatest = fromStructuredOutput;
    if (plainContent != null) {
      plainStreamingContent.replace(plainContent);
    } else if (!fromStructuredOutput) {
      // The plain accumulator holds UNESCAPED, details-stripped text; a
      // cumulative `content` frame can carry middleware-embedded <details>
      // wrappers that must not leak in verbatim, or a later snapshot merge
      // re-escapes them into literal &lt;details… text.
      plainStreamingContent.replace(initialPlainStreamingContent(content));
      seenStreamingToolCallKeys.clear();
    } else if (content.isEmpty) {
      plainStreamingContent.replace('');
    }
    replaceLastMessageContent(content);
    if (updateImages) {
      updateImagesFromCurrentContent();
    }
  }

  /// A server content snapshot supersedes everything streamed so far,
  /// including any raw reasoning tag the splitter is still holding or has
  /// open; later deltas continue from the snapshot, not from stale tag state.
  void replaceVisibleAssistantSnapshot(String content) {
    // Open WebUI renders output while it exists. Legacy text events update
    // a separate field there and must never erase its tool/reasoning blocks.
    if (latestResponseOutputItems.isNotEmpty) return;
    final previous = lastRawContentSnapshot;
    if (previous != null && content.startsWith(previous)) {
      // The visible content is still this stream's rendering of `previous`,
      // and the splitter still holds whatever tag fragment it ended on, so the
      // new suffix continues it exactly as a re-render would. Only suffixes the
      // full path would put in the plain accumulator unchanged qualify: `<`
      // may start a middleware <details> wrapper it strips, `&` an entity it
      // decodes.
      // An entity split at the boundary (`&quo` + `t;`) would also escape
      // that decoding, and so would a `>` completing a tag `previous` left
      // open (a `</details` split at the boundary).
      final suffix = content.substring(previous.length);
      if (!suffix.contains('<') &&
          !suffix.contains('&') &&
          !_endsInsidePossibleEntity(previous) &&
          !(suffix.contains('>') &&
              previous.lastIndexOf('<') > previous.lastIndexOf('>'))) {
        appendRawSnapshotSuffix(suffix);
        lastRawContentSnapshot = content;
        return;
      }
    }
    // Snapshots bypass the per-delta path: the server's non-streaming handler
    // never converts reasoning tags, and pipes that emit chat:message/replace
    // stream their own cumulative text. Re-feed the stream's splitter without
    // flushing so a tag fragment split at the snapshot boundary (`<thi`,
    // `</thi`) stays held for the next delta or the terminal flush.
    final openReasoningStartedAt = inReasoningBlock ? reasoningStartedAt : null;
    rawReasoningTags.reset();
    final events = rawReasoningTags.feed(content);
    final closedBlocks = events.whereType<RawReasoningTagEnd>().length;
    // The open block is the one already open only if no block closed since.
    final sameOpenBlock = closedBlocks == splitterClosedReasoningBlocks;
    final snapshot = _renderRawReasoningEvents(
      events,
      insideReasoning: rawReasoningTags.isInsideReasoning,
    );
    replaceVisibleAssistantContent(snapshot.content);
    lastRawContentSnapshot = content;
    splitterClosedReasoningBlocks = closedBlocks;
    final openReasoning = snapshot.openReasoning;
    if (openReasoning == null) return;
    // The snapshot ends inside an unterminated block: seed the reasoning
    // accumulators so a later delta (`more</think>`) extends and closes that
    // block instead of starting a second one. A block that was already open
    // keeps its start, or its duration would restart with every snapshot.
    inReasoningBlock = true;
    reasoningStartedAt =
        (sameOpenBlock ? openReasoningStartedAt : null) ?? clock();
    pendingReasoningRenderedAt = clock();
    reasoningPrefix = snapshot.openPrefix ?? '';
    reasoningContent = _StreamingTextAccumulator(openReasoning);
  }

  void appendVisibleAssistantStructuredOutput(
    StructuredOutputStreamingAppend projection,
  ) {
    lastRawContentSnapshot = null;
    resetStreamingReasoning();
    renderedStreamingContent.append(projection.content);
    plainStreamingContent.append(projection.plainContentDelta);
    renderedFromStructuredOutput = true;
    structuredProjectionIsVisible = true;
    structuredOutputIsLatest = true;
    appendToLastMessage(projection.content);
    updateImagesFromCurrentContent();
  }

  Set<String> structuredToolCallAliases(List<StructuredOutputBlock> blocks) {
    final aliases = <String>{};
    for (final block in blocks.whereType<StructuredOutputToolCallBlock>()) {
      final id = block.id.trim();
      if (id.isNotEmpty) aliases.add('id:$id');
      final name = block.name.trim();
      if (name.isNotEmpty) aliases.add('name:$name');
    }
    return aliases;
  }

  void syncSeenStructuredToolCalls(List<StructuredOutputBlock> blocks) {
    final aliases = structuredToolCallAliases(blocks);
    seenStreamingToolCallKeys
      ..clear()
      ..addAll(aliases);
  }

  void replaceVisibleAssistantStructuredOutput(
    List<StructuredOutputBlock> blocks,
  ) {
    rawReasoningTags.reset();
    splitterClosedReasoningBlocks = 0;
    if (blocks.isEmpty) {
      replaceVisibleAssistantContent('');
      seenStreamingToolCallKeys.clear();
      return;
    }
    // Recovery may deliver a newer snapshot after the streaming projector has
    // finalized. It must still update the visible row and persisted body.
    if (hasFinished) {
      replaceVisibleAssistantContent(
        renderStructuredOutputBlocks(blocks),
        fromStructuredOutput: true,
        plainContent: structuredOutputBlocksPlainText(blocks),
      );
      syncSeenStructuredToolCalls(blocks);
      return;
    }
    final projection = structuredOutputProjector.project(
      blocks,
      canAppend: structuredProjectionIsVisible,
      forceReplace: !structuredProjectionIsVisible,
    );
    syncSeenStructuredToolCalls(blocks);
    structuredOutputIsLatest = true;
    switch (projection) {
      case StructuredOutputStreamingAppend():
        appendVisibleAssistantStructuredOutput(projection);
      case StructuredOutputStreamingReplace(
        :final content,
        :final plainContent,
      ):
        replaceVisibleAssistantContent(
          content,
          fromStructuredOutput: true,
          plainContent: plainContent,
        );
      case null:
        break;
    }
  }

  void finalizeStructuredOutputProjection() {
    // Every applied OR deferred output snapshot sets structuredOutputIsLatest
    // back to true, so this bail only holds when a plain chunk was the very
    // last content-affecting operation with no snapshot after it — where the
    // accumulated visible text (full projection + chunk, kept complete by
    // syncProjectionToLatest) is the right terminal value.
    if (!structuredOutputIsLatest) return;
    final projection = structuredOutputProjector.finish();
    if (projection == null) return;
    if (projection.content == renderedStreamingContent.value) {
      lastRawContentSnapshot = null;
      plainStreamingContent.replace(projection.plainContent);
      return;
    }
    replaceVisibleAssistantContent(
      projection.content,
      fromStructuredOutput: true,
      plainContent: projection.plainContent,
    );
  }

  void finalizeStreamingReasoning({int? duration, bool updateImages = false}) {
    if (!inReasoningBlock) {
      if (updateImages) {
        updateImagesFromCurrentContent();
      }
      return;
    }
    lastRawContentSnapshot = null;

    renderedStreamingContent.replace(
      _prependReasoningDetails(
        reasoningPrefix,
        _buildStreamingReasoningDetails(
          reasoningContent.value,
          done: true,
          duration: duration ?? elapsedReasoningSeconds(),
        ),
      ),
    );
    replaceLastMessageContent(renderedStreamingContent.value);
    resetStreamingReasoning();

    if (updateImages) {
      updateImagesFromCurrentContent();
    }
  }

  // Wrap finishStreaming to always clear the cancel token, stop background
  // execution, and finalize any pending reasoning block before completion.
  void wrappedFinishStreaming() {
    if (hasFinished) return;
    flushRawReasoningTags();
    finalizeStreamingReasoning();
    finalizeStructuredOutputProjection();
    hasFinished = true;
    hasCompletedStreamingUi = true;

    normalCompletionReleaseInProgress = true;
    try {
      finishStreaming();
    } finally {
      normalCompletionReleaseInProgress = false;
      // The notifier normally invokes the same aggregate teardown while
      // releasing its transport handle. Keep cleanup local as well so direct
      // helper consumers cannot strand subscriptions or timers.
      disposeLocalStreamingResources(abandonStream: false);
    }
  }

  // For taskSocket transport, we still need a StreamController so the
  // StreamingResponseController can manage the stream lifecycle.
  // For httpStream/jsonCompletion, these are unused.
  StreamSubscription<dynamic>? httpSubscription;

  // Socket subscriptions list - starts empty so non-socket flows can finish via onComplete.
  // HTTP subscription is tracked separately and cleaned up in disposeSocketSubscriptions.
  final socketSubscriptions = <void Function()>[];
  void addSocketSubscription(void Function() dispose) {
    var disposed = false;
    socketSubscriptions.add(() {
      if (disposed) return;
      disposed = true;
      dispose();
    });
  }

  final hasSocketSignals = socketService != null;
  late final _MissedDoneRecovery missedDoneRecovery;

  // Only a task-socket stream waits on its socket for done.
  void startMissedDoneRecovery() {
    if (session.transport != ChatCompletionTransport.taskSocket ||
        !(hasSocketSignals || socketSubscriptions.isNotEmpty)) {
      return;
    }
    missedDoneRecovery.start();
  }

  void resetTerminalCompletionRecoveryStability() {
    stableNonTerminalTerminalRecoveryCount = 0;
    stableNonTerminalTerminalRecoverySignature = null;
  }

  void appendVisibleAssistantChunk(
    String chunk, {
    bool updateImages = true,
    bool includeInPlainContent = true,
  }) {
    if (chunk.isEmpty) return;
    lastRawContentSnapshot = null;
    if (includeInPlainContent) {
      // The projector defers full re-projections (geometric backoff), so the
      // visible content can trail the logical structured content. Appending a
      // plain chunk onto that stale prefix would permanently drop the
      // deferred middle: this flip of structuredOutputIsLatest also makes the
      // terminal finalizeStructuredOutputProjection bail. Materialize the
      // full projection first so the chunk lands on complete content.
      if (structuredOutputIsLatest) {
        final syncProjection = structuredOutputProjector
            .syncProjectionToLatest();
        if (syncProjection != null) {
          replaceVisibleAssistantContent(
            syncProjection.content,
            fromStructuredOutput: true,
            plainContent: syncProjection.plainContent,
          );
        }
      }
      renderedFromStructuredOutput = false;
      structuredProjectionIsVisible = false;
      structuredOutputIsLatest = false;
    }

    if (inReasoningBlock) {
      renderedStreamingContent.replace(
        _prependReasoningDetails(
              reasoningPrefix,
              _buildStreamingReasoningDetails(
                reasoningContent.value,
                done: true,
                duration: elapsedReasoningSeconds(),
              ),
            ) +
            chunk,
      );
      if (includeInPlainContent) {
        plainStreamingContent.append(chunk);
      }
      replaceLastMessageContent(renderedStreamingContent.value);
      resetStreamingReasoning();
    } else {
      renderedStreamingContent.append(chunk);
      if (includeInPlainContent) {
        plainStreamingContent.append(chunk);
      }
      appendToLastMessage(chunk);
    }

    if (updateImages) {
      updateImagesFromCurrentContent();
    }
  }

  void applyStreamingReasoningDelta(String chunk) {
    if (chunk.isEmpty || latestResponseOutputItems.isNotEmpty) return;
    lastRawContentSnapshot = null;

    structuredProjectionIsVisible = false;
    structuredOutputIsLatest = false;

    if (!inReasoningBlock) {
      syncRenderedStreamingContentFromState();
      inReasoningBlock = true;
      reasoningStartedAt = clock();
      reasoningPrefix = renderedStreamingContent.value;
      reasoningContent = _StreamingTextAccumulator();
      pendingReasoningRenderedAt = null;
    }

    reasoningContent.append(chunk);
    // A pending block shows collapsed, as a static "Thinking" header; its body
    // is only seen once someone opens it. Re-rendering the whole block for
    // every delta made the markdown pipeline re-parse it at the full flush
    // cadence for nothing (issue #751), so refresh it a few times a second.
    // Closing the block renders it in full regardless.
    final refreshAt = clock();
    final renderedAt = pendingReasoningRenderedAt;
    if (renderedAt != null) {
      final elapsed = refreshAt.difference(renderedAt);
      // A wall clock set back makes the elapsed time negative; treat the
      // window as over rather than wait out the adjustment.
      if (!elapsed.isNegative && elapsed < _pendingReasoningRefreshInterval) {
        final wait = _pendingReasoningRefreshInterval - elapsed;
        // Publish what is held back once the window ends, so a model pausing
        // mid-thought does not leave an opened body stale.
        pendingReasoningRefreshTimer ??= Timer(wait, () {
          pendingReasoningRefreshTimer = null;
          if (!inReasoningBlock || localResourcesDisposed) return;
          pendingReasoningRenderedAt = clock();
          publishPendingReasoning();
        });
        return;
      }
    }
    pendingReasoningRefreshTimer?.cancel();
    pendingReasoningRefreshTimer = null;
    pendingReasoningRenderedAt = refreshAt;
    publishPendingReasoning();
  }

  publishPendingReasoning = () {
    final deferredSnapshot = bufferProgressiveLastMessageSnapshot;
    if (deferredSnapshot != null) {
      final activePrefix = reasoningPrefix;
      final activeReasoning = reasoningContent;
      deferredSnapshot(() {
        final rendered = _prependReasoningDetails(
          activePrefix,
          _buildStreamingReasoningDetails(activeReasoning.value, done: false),
        );
        renderedStreamingContent.replace(rendered);
        return rendered;
      });
      return;
    }
    renderedStreamingContent.replace(
      _prependReasoningDetails(
        reasoningPrefix,
        _buildStreamingReasoningDetails(reasoningContent.value, done: false),
      ),
    );
    (bufferProgressiveLastMessageContent ?? bufferLastMessageContent)(
      renderedStreamingContent.value,
    );
  };

  void applyRawReasoningTagEvent(RawReasoningTagEvent event) {
    switch (event) {
      case RawReasoningTagText(:final text):
        appendVisibleAssistantChunk(text);
      case RawReasoningTagReasoning(:final text):
        applyStreamingReasoningDelta(text);
      case RawReasoningTagEnd():
        finalizeStreamingReasoning();
    }
  }

  /// Appends model-authored plain text, collapsing raw reasoning tags into
  /// reasoning details as they stream. Conduit-owned semantic HTML (tool
  /// status tiles) must go through [appendVisibleAssistantChunk] directly.
  void appendVisibleAssistantText(String chunk) {
    if (latestResponseOutputItems.isNotEmpty) return;
    // The splitter can change state without emitting anything (a held `<thi`
    // completed by `nk>`), so any delta ends the snapshot basis.
    lastRawContentSnapshot = null;
    for (final event in rawReasoningTags.feed(chunk)) {
      if (event is RawReasoningTagEnd) splitterClosedReasoningBlocks += 1;
      applyRawReasoningTagEvent(event);
    }
  }

  appendRawSnapshotSuffix = appendVisibleAssistantText;

  flushRawReasoningTags = () {
    for (final event in rawReasoningTags.flush()) {
      applyRawReasoningTagEvent(event);
    }
  };

  /// Before an interleaved event (tool tile, explicit reasoning delta), held
  /// answer text must land first to keep stream order. Inside an open block
  /// the held fragment is a possible closer (`</thi`); it belongs to the
  /// collapsed body, where order is invisible, and flushing it would stop the
  /// later `nk>` from closing the block and swallow the answer into it.
  void flushRawReasoningTagsForInterleavedEvent() {
    if (rawReasoningTags.isInsideReasoning) return;
    flushRawReasoningTags();
  }

  void handleStreamingChoiceDelta(Map<dynamic, dynamic> delta) {
    final reasoning = openWebUIStreamingReasoningDelta(delta);
    if (reasoning.isNotEmpty) {
      flushRawReasoningTagsForInterleavedEvent();
      applyStreamingReasoningDelta(reasoning);
    }

    final content = delta['content']?.toString() ?? '';
    if (content.isNotEmpty) {
      appendVisibleAssistantText(content);
    }
  }

  String? toolCallNameFromPayload(Map<dynamic, dynamic> call) {
    final function = call['function'];
    final rawName = function is Map ? function['name'] : call['name'];
    final name = rawName?.toString().trim();
    return name == null || name.isEmpty ? null : name;
  }

  Set<String> toolCallAliasesFromPayload(Map<dynamic, dynamic> call) {
    final aliases = <String>{};
    final rawId = call['id'] ?? call['call_id'] ?? call['tool_call_id'];
    final id = rawId?.toString().trim();
    if (id != null && id.isNotEmpty) aliases.add('id:$id');
    final name = toolCallNameFromPayload(call);
    if (name != null) aliases.add('name:$name');
    return aliases;
  }

  String? toolCallKeyFromPayload(Map<dynamic, dynamic> call) {
    final aliases = toolCallAliasesFromPayload(call);
    for (final alias in aliases) {
      if (alias.startsWith('id:')) return alias;
    }
    return aliases.isEmpty ? null : aliases.first;
  }

  void handleToolCallStatus(String name, {String? key}) {
    if (name.isEmpty) return;
    final toolCallKey = key?.trim().isNotEmpty == true ? key! : 'name:$name';
    if (!seenStreamingToolCallKeys.add(toolCallKey)) {
      return;
    }
    final status = renderSemanticMessageBlocks([
      SemanticDetailsBlock.toolCall(
        id: '',
        name: name,
        arguments: null,
        done: false,
      ),
    ]);
    // Held-back model text must land before the tile to keep stream order.
    flushRawReasoningTagsForInterleavedEvent();
    appendVisibleAssistantChunk(
      '\n$status\n',
      updateImages: false,
      includeInPlainContent: false,
    );
  }

  void handleStreamingToolCallStatuses(dynamic rawToolCalls) {
    if (latestResponseOutputItems.isNotEmpty) return;
    if (rawToolCalls is! List) {
      return;
    }

    for (final call in rawToolCalls) {
      if (call is! Map) {
        continue;
      }
      final name = toolCallNameFromPayload(call);
      if (name != null) {
        handleToolCallStatus(name, key: toolCallKeyFromPayload(call));
      }
    }
  }

  late final bool Function({
    required String targetId,
    required _AssistantServerPatch Function(ChatMessage current) buildPatch,
  })
  applyAssistantServerPatch;

  /// Folds one Responses-style event onto the locally rebuilt output list and
  /// projects it through the same structured-output path a cumulative
  /// `output` snapshot takes. Shared by the `response:completion` socket
  /// event and by SSE frames from providers that speak the Responses API.
  void applyResponseStreamEvent(
    Map<dynamic, dynamic> event, {
    required String targetId,
  }) {
    final eventType = event['type']?.toString() ?? '';
    if (eventType == 'response.failed') {
      // Terminal failure: keep whatever output landed, then surface the state
      // so a trailing [DONE] cannot finish the turn as a clean success.
      final response = event['response'];
      final error = response is Map ? response['error'] : null;
      final text = error is Map
          ? error['message']?.toString()
          : error?.toString();
      final message = text == null || text.trim().isEmpty
          ? 'The response failed.'
          : text;
      applyAssistantServerPatch(
        targetId: targetId,
        buildPatch: (_) =>
            _AssistantServerPatch(error: answerError(message, raw: error)),
      );
    } else if (eventType == 'response.incomplete') {
      // Upstream contract (middleware.handle_responses_streaming_event): a
      // cut-off response is not an error. The server keeps the output, runs
      // the turn to its normal `done`, and the web client shows no banner.
      // Raising an error here painted "stopped before it was complete" under
      // the answer until that `done` cleared it again.
      DebugLogger.log(
        'response.incomplete: keeping output without an error',
        scope: 'streaming/helper',
      );
    }
    if (!openWebUIResponseStreamEventTouchesOutput(eventType)) return;
    latestResponseOutputItems = applyOpenWebUIResponseStreamEvent(
      latestResponseOutputItems,
      event,
    );
    final responseBlocks = parseOpenWebUIStructuredOutput(
      latestResponseOutputItems,
    );
    replaceVisibleAssistantStructuredOutput(responseBlocks);
    if (openWebUIResponseStreamEventIsStructural(eventType) &&
        latestResponseOutputItems.isNotEmpty) {
      final persistedItems = List<Map<String, dynamic>>.unmodifiable(
        latestResponseOutputItems,
      );
      applyAssistantServerPatch(
        targetId: targetId,
        buildPatch: (current) => _AssistantServerPatch(output: persistedItems),
      );
    }
  }

  void applyParsedOpenWebUIUpdate(
    OpenWebUIStreamUpdate update, {
    required void Function() onDone,
    void Function()? onStructuredDoneEvent,
    bool Function(String type, Object? data)? handleEvent,
  }) {
    switch (update) {
      case OpenWebUIContentDelta(:final content):
        appendVisibleAssistantText(content);

      case OpenWebUIContentSnapshot(:final content):
        replaceVisibleAssistantSnapshot(content);

      case OpenWebUIReasoningDelta(:final content):
        flushRawReasoningTagsForInterleavedEvent();
        applyStreamingReasoningDelta(content);

      case OpenWebUIOutputUpdate(:final output):
        latestResponseOutputItems = mergeOpenWebUIReasoningTiming(
          latestResponseOutputItems,
          _normalizeJsonMapList(output),
        );
        replaceVisibleAssistantStructuredOutput(
          parseOpenWebUIStructuredOutput(latestResponseOutputItems),
        );
        applyAssistantServerPatch(
          targetId: assistantMessageId,
          buildPatch: (_) =>
              _AssistantServerPatch(output: latestResponseOutputItems),
        );

      case OpenWebUIUsageUpdate(:final usage):
        if (usage.isNotEmpty) {
          applyAssistantServerPatch(
            targetId: assistantMessageId,
            buildPatch: (_) => _AssistantServerPatch(usage: usage),
          );
        }

      case OpenWebUISourcesUpdate(:final sources):
        final parsed = parseOpenWebUISourceList(sources);
        if (parsed.isNotEmpty) {
          applyAssistantServerPatch(
            targetId: assistantMessageId,
            buildPatch: (current) => _AssistantServerPatch(
              sources: _mergeSourceReferences(
                existing: current.sources,
                incoming: parsed,
              ),
            ),
          );
        }

      case OpenWebUIResponseStreamEvent(:final event):
        applyResponseStreamEvent(event, targetId: assistantMessageId);

      case OpenWebUIEventUpdate(:final type, :final data):
        final eventPayload = _asStringMap(data);
        if (type == 'chat:completion' && eventPayload?['done'] == true) {
          onStructuredDoneEvent?.call();
        }
        handleEvent?.call(type, data);

      case OpenWebUISelectedModelUpdate(:final selectedModelId):
        applyAssistantServerPatch(
          targetId: assistantMessageId,
          buildPatch: (_) => _AssistantServerPatch(
            metadata: {'selectedModelId': selectedModelId, 'arena': true},
            mergeMetadata: true,
          ),
        );

      case OpenWebUIErrorUpdate(:final error):
        applyAssistantServerPatch(
          targetId: assistantMessageId,
          buildPatch: (_) => _AssistantServerPatch(
            error: answerError(error['message']?.toString(), raw: error),
          ),
        );

      case OpenWebUIStreamDone():
        onDone();
    }
  }

  void settleVisibleStreamingContent() {
    if (hasCompletedStreamingUi) return;
    flushRawReasoningTags();
    finalizeStreamingReasoning();
    flushStreamingBuffer();
    applyAssistantServerPatch(
      targetId: assistantMessageId,
      buildPatch: (_) => const _AssistantServerPatch(
        metadata: {'responseDone': true},
        mergeMetadata: true,
      ),
    );
    hasCompletedStreamingUi = true;
    resetTerminalCompletionRecoveryStability();
  }

  // Shared helper to poll server for message content with exponential backoff.
  // Used by watchdog timeout and reconnection handler to recover from missed events.
  // Returns (content, followUps, isDone, errorContent) or null if fetch fails
  // or the message is not found.
  String? extractServerErrorContent(dynamic rawError) {
    if (rawError == null) {
      return null;
    }
    if (rawError is String && rawError.isNotEmpty) {
      return rawError;
    }
    final errorMap = _asStringMap(rawError);
    if (errorMap == null) {
      return null;
    }
    final content = errorMap['content']?.toString().trim();
    if (content != null && content.isNotEmpty) {
      return content;
    }
    final message = errorMap['message']?.toString().trim();
    if (message != null && message.isNotEmpty) {
      return message;
    }
    final detail = errorMap['detail']?.toString().trim();
    if (detail != null && detail.isNotEmpty) {
      return detail;
    }
    final nestedError = _asStringMap(errorMap['error']);
    final nestedMessage = nestedError?['message']?.toString().trim();
    if (nestedMessage != null && nestedMessage.isNotEmpty) {
      return nestedMessage;
    }
    return '';
  }

  String extractServerMessageContent(dynamic rawContent) {
    if (rawContent is String) {
      return rawContent;
    }
    if (rawContent is List) {
      final textItem = rawContent.firstWhere(
        (item) =>
            item is Map &&
            (item['type'] == 'text' || item['type'] == 'output_text'),
        orElse: () => null,
      );
      if (textItem is Map) {
        return textItem['text']?.toString() ?? '';
      }
    }
    return '';
  }

  bool localMessageProvidesFallbackContext(ChatMessage? message) {
    if (message == null) {
      return false;
    }
    if (message.content.trim().isNotEmpty) {
      return true;
    }
    final error = message.error?.content?.trim();
    return error != null && error.isNotEmpty;
  }

  ({ChatMessage message, String comparisonContent})
  readLocalMessageComparisonSnapshot(ChatMessage localMessage) {
    if (localMessage.role != 'assistant' ||
        localMessage.id != assistantMessageId) {
      return (message: localMessage, comparisonContent: localMessage.content);
    }

    flushStreamingBuffer();

    final refreshedMessage =
        getMessages()
            .where((message) => message.id == localMessage.id)
            .firstOrNull ??
        localMessage;
    var comparisonContent = refreshedMessage.content;
    final visibleContent = getVisibleStreamingContent();
    if (visibleContent != null &&
        visibleContent.isNotEmpty &&
        visibleContent.length >= comparisonContent.length) {
      comparisonContent = visibleContent;
    }

    return (message: refreshedMessage, comparisonContent: comparisonContent);
  }

  bool serverMessageMatchesLocalContext(
    Map<String, dynamic>? serverMessage,
    ChatMessage localMessage,
  ) {
    if (serverMessage == null ||
        serverMessage['role']?.toString() != localMessage.role) {
      return false;
    }

    final serverId = serverMessage['id']?.toString();
    if (serverId != null &&
        serverId.isNotEmpty &&
        serverId == localMessage.id) {
      return true;
    }

    final localComparison = readLocalMessageComparisonSnapshot(localMessage);
    final localContent = localComparison.comparisonContent.trim();
    final serverContent = extractServerMessageContent(serverMessage['content'])
        .trim();
    if (localContent.isNotEmpty && serverContent.isNotEmpty) {
      return localContent == serverContent;
    }

    final localError = localComparison.message.error?.content?.trim();
    final serverError = extractServerErrorContent(serverMessage['error'])
        ?.trim();
    return localError != null &&
        localError.isNotEmpty &&
        serverError != null &&
        serverError.isNotEmpty &&
        localError == serverError;
  }

  bool conversationMessageMatchesLocalContext(
    ChatMessage? serverMessage,
    ChatMessage localMessage,
  ) {
    if (serverMessage == null || serverMessage.role != localMessage.role) {
      return false;
    }

    if (serverMessage.id == localMessage.id) {
      return true;
    }

    final localComparison = readLocalMessageComparisonSnapshot(localMessage);
    final localContent = localComparison.comparisonContent.trim();
    final serverContent = serverMessage.content.trim();
    if (localContent.isNotEmpty && serverContent.isNotEmpty) {
      return localContent == serverContent;
    }

    final localError = localComparison.message.error?.content?.trim();
    final serverError = serverMessage.error?.content?.trim();
    return localError != null &&
        localError.isNotEmpty &&
        serverError != null &&
        serverError.isNotEmpty &&
        localError == serverError;
  }

  Map<String, dynamic>? findServerMessageInList(dynamic rawMessages) {
    if (rawMessages is! List) {
      return null;
    }
    final targetIds = currentServerMessageIds().toSet();
    final serverMsg = rawMessages.firstWhere(
      (m) => m is Map && targetIds.contains(m['id']?.toString()),
      orElse: () => null,
    );
    return _asStringMap(serverMsg);
  }

  Map<String, dynamic>? findServerAssistantByReverseOrdinal(
    dynamic rawMessages,
  ) {
    if (rawMessages is! List) {
      return null;
    }
    final targetOrdinal = targetAssistantReverseOrdinal();
    if (targetOrdinal == null) {
      return null;
    }

    final neighbors = targetAssistantNeighbors();
    final usePreviousContext = localMessageProvidesFallbackContext(
      neighbors.previous,
    );
    final useNextContext = localMessageProvidesFallbackContext(neighbors.next);
    if (!usePreviousContext && !useNextContext) {
      return null;
    }

    var assistantOrdinal = 0;
    for (var index = rawMessages.length - 1; index >= 0; index--) {
      final message = _asStringMap(rawMessages[index]);
      if (message == null || message['role']?.toString() != 'assistant') {
        continue;
      }
      if (assistantOrdinal == targetOrdinal) {
        final previous = index > 0
            ? _asStringMap(rawMessages[index - 1])
            : null;
        final next = index + 1 < rawMessages.length
            ? _asStringMap(rawMessages[index + 1])
            : null;
        final previousMatches =
            !usePreviousContext ||
            serverMessageMatchesLocalContext(previous, neighbors.previous!);
        final nextMatches =
            !useNextContext ||
            serverMessageMatchesLocalContext(next, neighbors.next!);
        if (previousMatches && nextMatches) {
          return message;
        }
        return null;
      }
      assistantOrdinal++;
    }

    return null;
  }

  ChatMessage? findConversationAssistantByReverseOrdinal(
    List<ChatMessage> messages,
  ) {
    final targetOrdinal = targetAssistantReverseOrdinal();
    if (targetOrdinal == null) {
      return null;
    }

    final neighbors = targetAssistantNeighbors();
    final usePreviousContext = localMessageProvidesFallbackContext(
      neighbors.previous,
    );
    final useNextContext = localMessageProvidesFallbackContext(neighbors.next);
    if (!usePreviousContext && !useNextContext) {
      return null;
    }

    var assistantOrdinal = 0;
    for (var index = messages.length - 1; index >= 0; index--) {
      final message = messages[index];
      if (message.role != 'assistant') {
        continue;
      }
      if (assistantOrdinal == targetOrdinal) {
        final previous = index > 0 ? messages[index - 1] : null;
        final next = index + 1 < messages.length ? messages[index + 1] : null;
        final previousMatches =
            !usePreviousContext ||
            conversationMessageMatchesLocalContext(
              previous,
              neighbors.previous!,
            );
        final nextMatches =
            !useNextContext ||
            conversationMessageMatchesLocalContext(next, neighbors.next!);
        if (previousMatches && nextMatches) {
          return message;
        }
        return null;
      }
      assistantOrdinal++;
    }

    return null;
  }

  Future<_ServerMessageSnapshot?> pollServerForMessage({
    int attempt = 0,
    int maxAttempts = 3,
    bool inferDoneFromMissingStreaming = true,
    bool rethrowLastFailure = false,
    bool Function()? isCurrent,
  }) async {
    if (isObsoleteStream) {
      return null;
    }
    final errorRevisionAtRead = errorRevision;
    try {
      final chatId = activeConversationId;
      if (chatId == null || chatId.isEmpty || isTemporaryChat(chatId)) {
        return null;
      }

      final resp = await api.dio.get('/api/v1/chats/$chatId');
      // A poll something newer made stale must not bind the reply's server
      // message either.
      if (isObsoleteStream || !(isCurrent?.call() ?? true)) {
        return null;
      }
      final data = resp.data as Map<String, dynamic>?;
      final chatObj = data?['chat'] as Map<String, dynamic>?;
      if (chatObj == null && data == null) return null;

      final history = _asStringMap(chatObj?['history']);
      final historyMessages = _asStringMap(history?['messages']);
      Map<String, dynamic>? serverMsg;
      for (final targetId in currentServerMessageIds()) {
        serverMsg = _asStringMap(historyMessages?[targetId]);
        if (serverMsg != null) {
          break;
        }
      }
      serverMsg ??=
          findServerMessageInList(chatObj?['messages']) ??
          findServerMessageInList(data?['messages']);
      serverMsg ??=
          findServerAssistantByReverseOrdinal(chatObj?['messages']) ??
          findServerAssistantByReverseOrdinal(data?['messages']);
      if (serverMsg == null) return null;
      bindRecoveredRemoteMessageId(
        serverMsg['id']?.toString(),
        source: 'poll recovery',
      );

      // Extract content. OWUI 0.11 does not persist a flat content string
      // for a normal completion — the durable body is the output[] item
      // array, so a reasoning/structured turn's raw content is ''. Recovery
      // must render output[] the same way the snapshot parser does, or a
      // socket that missed the final frames can never restore the tail and
      // finishes the turn truncated.
      var content = extractServerMessageContent(serverMsg['content']);
      final rawOutput = serverMsg['output'];
      if (rawOutput is List && rawOutput.isNotEmpty) {
        content = renderStructuredOutputBlocks(
          parseOpenWebUIStructuredOutput(
            mergeOpenWebUIReasoningTiming(
              latestResponseOutputItems,
              _normalizeJsonMapList(rawOutput),
            ),
          ),
        );
      }

      // Extract follow-ups (check both camelCase and snake_case keys)
      // Use _parseFollowUpsField for consistent parsing with socket handler
      final followUpsRaw = serverMsg['followUps'] ?? serverMsg['follow_ups'];
      final followUps = _parseFollowUpsField(followUpsRaw);
      final errorContent = extractServerErrorContent(serverMsg['error']);
      final rawError = serverMsg['error'];
      // Read here, from the whole of the saved error: what reaches the
      // answer is its words.
      final errorRelay = errorContent == null
          ? null
          : answerError(
              errorContent,
              recorded: rawError is Map
                  ? tetherRelayFailureFromJson(rawError[kTetherRelayErrorKey])
                  : null,
              raw: rawError,
            ).relay;

      // Check completion status
      final isDone =
          serverMsg['done'] == true ||
          (inferDoneFromMissingStreaming &&
              serverMsg['done'] != false &&
              serverMsg['isStreaming'] != true &&
              (content.isNotEmpty || errorContent != null));

      return (
        content: content,
        output: rawOutput is List ? _normalizeJsonMapList(rawOutput) : null,
        followUps: followUps,
        isDone: isDone,
        errorContent: errorContent,
        errorRelay: errorRelay,
        errorRevision: errorRevisionAtRead,
      );
    } catch (e) {
      DebugLogger.log(
        'Server poll failed (attempt ${attempt + 1}/$maxAttempts): $e',
        scope: 'streaming/helper',
      );

      // Linear backoff retry (1s, 2s, 3s)
      if (attempt < maxAttempts - 1) {
        final backoffMs = (attempt + 1) * 1000;
        await Future.delayed(Duration(milliseconds: backoffMs));
        if (isObsoleteStream) {
          return null;
        }
        return pollServerForMessage(
          attempt: attempt + 1,
          maxAttempts: maxAttempts,
          inferDoneFromMissingStreaming: inferDoneFromMissingStreaming,
          rethrowLastFailure: rethrowLastFailure,
          isCurrent: isCurrent,
        );
      }

      if (rethrowLastFailure) rethrow;
      return null;
    }
  }

  // A temporary chat keeps nothing on the server to poll. Open WebUI 0.13
  // sends its events only to the socket session that owns it, so after a
  // reconnect the new session [sessionId] takes it over, and the snapshot of
  // the running reply restores what the old session missed. With no task
  // left the reply was lost with the connection, as the web client says.
  // Null before 0.13, where the events reach every session of the account,
  // and whenever the answer cannot be trusted: the server also refuses a
  // session that dropped again before it asked, and the next reconnect asks
  // again. A failed request is tried again while the session lasts.
  Future<_ServerMessageSnapshot?> resumeTemporaryChatSnapshot(
    String chatId,
    String sessionId, {
    required bool Function() sessionIsCurrent,
    int attempt = 0,
    int maxAttempts = 3,
  }) async {
    if (isObsoleteStream || hasFinished || !sessionIsCurrent()) {
      return null;
    }
    final errorRevisionAtRead = errorRevision;
    final TemporaryChatResume? resumed;
    try {
      resumed = await api.resumeTemporaryChat(chatId, sessionId: sessionId);
    } on TemporaryChatUnavailable {
      if (isObsoleteStream || !sessionIsCurrent()) {
        return null;
      }
      return (
        content: '',
        output: null,
        followUps: const <String>[],
        isDone: true,
        errorContent: TemporaryChatUnavailable.userMessage,
        errorRelay: null,
        errorRevision: errorRevisionAtRead,
      );
    } catch (e) {
      DebugLogger.log(
        'Temporary chat resume failed (attempt ${attempt + 1}/$maxAttempts): '
        '$e',
        scope: 'streaming/helper',
      );
      if (attempt >= maxAttempts - 1 || hasFinished) {
        return null;
      }
      await Future<void>.delayed(Duration(seconds: attempt + 1));
      return resumeTemporaryChatSnapshot(
        chatId,
        sessionId,
        sessionIsCurrent: sessionIsCurrent,
        attempt: attempt + 1,
        maxAttempts: maxAttempts,
      );
    }
    // An answer for a session that has since changed says nothing of the
    // current one; the newer reconnect asks again.
    if (isObsoleteStream || resumed == null || !sessionIsCurrent()) {
      return null;
    }
    Map<String, dynamic>? stream;
    for (final targetId in currentServerMessageIds()) {
      stream = resumed.streamFor(targetId);
      if (stream != null) {
        break;
      }
    }
    final rawOutput = stream?['output'];
    final output = rawOutput is List ? _normalizeJsonMapList(rawOutput) : null;
    final content = output != null && output.isNotEmpty
        ? renderStructuredOutputBlocks(
            parseOpenWebUIStructuredOutput(
              mergeOpenWebUIReasoningTiming(latestResponseOutputItems, output),
            ),
          )
        : stream?['content']?.toString() ?? '';
    final lost = resumed.taskIds.isEmpty;
    return (
      content: content,
      output: output,
      followUps: const <String>[],
      isDone: lost,
      errorContent: lost ? TemporaryChatResume.connectionLostMessage : null,
      errorRelay: null,
      errorRevision: errorRevisionAtRead,
    );
  }

  applyAssistantServerPatch =
      ({
        required String targetId,
        required _AssistantServerPatch Function(ChatMessage current) buildPatch,
      }) {
        var applied = false;
        updateMessageById(targetId, (current) {
          final patch = buildPatch(current);
          final nextContent = patch.content ?? current.content;
          final nextFollowUps = patch.followUps == null
              ? current.followUps
              : List<String>.from(patch.followUps!);
          final nextStatusHistory = patch.statusHistory == null
              ? current.statusHistory
              : List<ChatStatusUpdate>.from(patch.statusHistory!);
          final nextSources = patch.sources == null
              ? current.sources
              : List<ChatSourceReference>.from(patch.sources!);
          final nextUsage = patch.usage == null
              ? current.usage
              : Map<String, dynamic>.from(patch.usage!);
          final nextOutput = patch.output == null
              ? current.output
              : _copyJsonMapList(patch.output!);
          final nextFiles = patch.files == null
              ? current.files
              : _copyJsonMapList(patch.files!);
          final nextEmbeds = patch.embeds == null
              ? current.embeds
              : _copyJsonMapList(patch.embeds!);
          final nextMetadata = patch.metadata == null
              ? current.metadata
              : patch.mergeMetadata
              ? <String, dynamic>{...?current.metadata, ...patch.metadata!}
              : Map<String, dynamic>.from(patch.metadata!);
          final nextIsStreaming = patch.isStreaming ?? current.isStreaming;
          final nextError = patch.clearError
              ? null
              : patch.error ?? current.error;
          if (current.content == nextContent &&
              const ListEquality<Object?>().equals(
                current.followUps,
                nextFollowUps,
              ) &&
              _statusHistoriesEquivalent(
                current.statusHistory,
                nextStatusHistory,
              ) &&
              const ListEquality<Object?>().equals(
                current.sources,
                nextSources,
              ) &&
              _deepEquals(current.usage, nextUsage) &&
              _deepEquals(current.output, nextOutput) &&
              _deepEquals(current.files, nextFiles) &&
              _deepEquals(current.embeds, nextEmbeds) &&
              _deepEquals(current.metadata, nextMetadata) &&
              current.isStreaming == nextIsStreaming &&
              current.error == nextError) {
            return current;
          }
          if (current.error != nextError) errorRevision++;
          applied = true;
          return current.copyWith(
            content: nextContent,
            followUps: nextFollowUps,
            statusHistory: nextStatusHistory,
            sources: nextSources,
            usage: nextUsage,
            output: nextOutput,
            files: nextFiles,
            embeds: nextEmbeds,
            metadata: nextMetadata,
            isStreaming: nextIsStreaming,
            error: nextError,
          );
        });
        return applied;
      };

  // Helper to apply server content if it's better than local.
  // Returns true if content was applied, so caller can trigger image sync.
  bool applyServerContent(
    String content,
    List<String> followUps, {
    required bool finishIfDone,
    required bool isDone,
    required String source,
    List<Map<String, dynamic>>? output,
    String? errorContent,
    TetherRelayFailure? errorRelay,
    required int errorRevisionAtRead,
  }) {
    if (isObsoleteStream) {
      return false;
    }
    final msgs = getMessages();
    final targetIndex = msgs.indexWhere(
      (message) =>
          message.id == assistantMessageId && message.role == 'assistant',
    );
    if (targetIndex == -1) return false;
    final target = msgs[targetIndex];
    final isVisibleTarget =
        targetIndex == msgs.length - 1 && msgs.last.role == 'assistant';
    final comparisonSnapshot = readLocalMessageComparisonSnapshot(target);
    final comparisonLength = comparisonSnapshot.comparisonContent.length;
    final visibleTargetIsStreaming = comparisonSnapshot.message.isStreaming;

    var applied = false;

    // An error that arrived while the copy was read is newer than it.
    final adoptsError =
        errorContent != null && errorRevision == errorRevisionAtRead;
    if (adoptsError) {
      DebugLogger.log(
        '$source: adopting server error',
        scope: 'streaming/helper',
      );
    }

    // Compare answer bodies with rendered semantic <details> wrappers
    // stripped: local and server renders carry different attributes (for
    // example a real reasoning duration vs the locally injected duration="0"),
    // so raw lengths can grow while the actual answer shrinks — a mid-write
    // server body with a long reasoning block and a partial answer must not
    // replace a complete local answer.
    final localComparableBody = stripRenderedSemanticDetails(
      comparisonSnapshot.comparisonContent,
    );
    final serverComparableBody = stripRenderedSemanticDetails(content);
    // Equal bodies keep the local render: the server never stores timing
    // for provider-owned reasoning items, so its equal-length copy would
    // only strip the duration the client measured while streaming.
    final shouldAdoptOutput =
        output != null &&
        !serverBodyTruncatesLocal(
          comparisonSnapshot.comparisonContent,
          content,
        ) &&
        !serverBodyDropsLocalSemanticDetails(
          comparisonSnapshot.comparisonContent,
          content,
        );
    final shouldAdoptContent =
        shouldAdoptOutput ||
        (content.isNotEmpty &&
            !serverBodyDropsLocalSemanticDetails(
              comparisonSnapshot.comparisonContent,
              content,
            ) &&
            !serverBodyDropsLocalReasoningTiming(
              comparisonSnapshot.comparisonContent,
              content,
            ) &&
            serverComparableBody.length > localComparableBody.length);
    if (shouldAdoptContent) {
      DebugLogger.log(
        '$source: adopting server content (${content.length} chars)',
        scope: 'streaming/helper',
      );
      if (isVisibleTarget) {
        if (shouldAdoptOutput) {
          latestResponseOutputItems = mergeOpenWebUIReasoningTiming(
            latestResponseOutputItems,
            output,
          );
          if (latestResponseOutputItems.isEmpty) {
            replaceVisibleAssistantSnapshot(content);
          } else {
            replaceVisibleAssistantStructuredOutput(
              parseOpenWebUIStructuredOutput(latestResponseOutputItems),
            );
          }
        } else if (latestResponseOutputItems.isEmpty) {
          replaceVisibleAssistantSnapshot(content);
        }
        applied = true;
      }
    }

    if (content.isNotEmpty && isVisibleTarget && !shouldAdoptContent) {
      DebugLogger.log(
        '$source: keeping fresher visible content '
        '($comparisonLength > ${content.length})',
        scope: 'streaming/helper',
      );
    }

    applied =
        applyAssistantServerPatch(
          targetId: assistantMessageId,
          buildPatch: (current) => _AssistantServerPatch(
            content: shouldAdoptContent && !isVisibleTarget ? content : null,
            output: shouldAdoptOutput ? output : null,
            followUps: followUps.isNotEmpty ? followUps : null,
            metadata: adoptsError
                ? {'openwebuiRecoverableError': !isDone}
                : null,
            mergeMetadata: true,
            // The server saves an error's words, not its code: the same words
            // keep the relay already recorded here.
            error: adoptsError
                ? answerError(
                    errorContent.isNotEmpty ? errorContent : null,
                    recorded:
                        errorRelay ??
                        (errorContent.isNotEmpty &&
                                current.error?.content == errorContent
                            ? current.error?.relay
                            : null),
                  )
                : null,
          ),
        ) ||
        applied;

    if (shouldAdoptContent && isVisibleTarget) {
      if (finishIfDone && isDone && visibleTargetIsStreaming) {
        wrappedFinishStreaming();
      }
      return true;
    }

    if (finishIfDone && isDone && isVisibleTarget) {
      wrappedFinishStreaming();
      return true;
    }

    return applied;
  }

  bool refreshingSnapshot = false;
  bool queuedSnapshotRefresh = false;
  bool queuedAuthoritativeSnapshotRecovery = false;
  Future<void> refreshConversationSnapshot({
    bool recoverAuthoritativeState = false,
  }) async {
    if (isObsoleteStream || ownsStreamContext?.call() == false) return;
    if (refreshingSnapshot) {
      queuedSnapshotRefresh = true;
      queuedAuthoritativeSnapshotRecovery |= recoverAuthoritativeState;
      return;
    }
    final chatId = activeConversationId;
    if (chatId == null || chatId.isEmpty || isTemporaryChat(chatId)) {
      return;
    }
    refreshingSnapshot = true;
    final errorRevisionAtRead = errorRevision;
    try {
      // The server save already happened via POST /api/chat/completed; the
      // pull persists the resulting blob locally (under the chat lock) and
      // returns it for the followUps/sources/usage patch below.
      Conversation? pulled;
      if (pullChatSnapshot != null) {
        try {
          pulled = await pullChatSnapshot(chatId);
        } catch (_) {
          pulled = null;
        }
      }
      // Teardown may have happened while the owner-scoped pull was in flight.
      // In that case the pull deliberately returns null; do not interpret the
      // null as permission to issue a fallback request through the retired
      // stream's API client.
      if (isObsoleteStream || ownsStreamContext?.call() == false) {
        return;
      }
      final conversation = pulled ?? await api.getConversation(chatId);
      if (isObsoleteStream || ownsStreamContext?.call() == false) {
        return;
      }

      if (conversation.title.isNotEmpty && conversation.title != 'New Chat') {
        onChatTitleUpdated?.call(conversation.title);
      }

      if (conversation.messages.isEmpty) {
        return;
      }

      final targetMessageIds = currentServerMessageIds().toSet();
      ChatMessage? foundAssistant;
      for (final message in conversation.messages.reversed) {
        if (message.role == 'assistant' &&
            targetMessageIds.contains(message.id)) {
          foundAssistant = message;
          break;
        }
      }

      // Local buffers can omit older history, so the fallback still aligns by
      // recent assistant slot, but only accepts the candidate when the
      // surrounding persisted prompt context matches the local neighbors.
      foundAssistant ??= findConversationAssistantByReverseOrdinal(
        conversation.messages,
      );

      if (foundAssistant != null) {
        bindRecoveredRemoteMessageId(
          foundAssistant.id,
          source: 'snapshot recovery',
        );
      }

      final assistant = foundAssistant;
      if (assistant == null) {
        return;
      }

      if (recoverAuthoritativeState &&
          assistant.output != null &&
          !serverBodyTruncatesLocal(
            renderedStreamingContent.value,
            assistant.content,
          ) &&
          !serverBodyDropsLocalSemanticDetails(
            renderedStreamingContent.value,
            assistant.content,
          )) {
        latestResponseOutputItems = mergeOpenWebUIReasoningTiming(
          latestResponseOutputItems,
          _normalizeJsonMapList(assistant.output),
        );
        replaceVisibleAssistantStructuredOutput(
          parseOpenWebUIStructuredOutput(latestResponseOutputItems),
        );
      }
      applyAssistantServerPatch(
        targetId: assistantMessageId,
        buildPatch: (current) {
          // Preserve existing usage if server doesn't have it yet (issue #274)
          // Usage is captured from streaming but may not be persisted on server
          final effectiveUsage = assistant.usage ?? current.usage;
          final nextFollowUps = assistant.followUps.isNotEmpty
              ? List<String>.from(assistant.followUps)
              : current.followUps;
          final nextStatusHistory =
              assistant.statusHistory.isEmpty && current.isStreaming
              ? current.statusHistory
              : mergeStatusHistoryPreservingSettledLocal(
                  current.statusHistory,
                  assistant.statusHistory,
                );
          final nextSources =
              assistant.sources.isNotEmpty || !current.isStreaming
              ? assistant.sources
              : current.sources;
          final authoritativeTerminal =
              assistant.metadata?['responseDone'] == true;
          final preserveActiveLocalStream =
              current.isStreaming && !authoritativeTerminal;
          final recoveredStreamingState =
              !authoritativeTerminal &&
              (preserveActiveLocalStream || assistant.isStreaming);
          // Replay-gap recovery can race the server's own persistence of the
          // turn: a snapshot whose answer body is a strict prefix of the local
          // streamed content is mid-write, not authoritative. Keep the local
          // body then. Rendered semantic <details> wrappers are stripped
          // before comparing — their attributes (reasoning duration, done
          // flags) differ between local and server renders and would defeat
          // the prefix check.
          final keepLocalContent =
              serverBodyTruncatesLocal(current.content, assistant.content) ||
              serverBodyDropsLocalSemanticDetails(
                current.content,
                assistant.content,
              );
          // An error that arrived while the copy was read is newer than it.
          final adoptsError =
              recoverAuthoritativeState && errorRevision == errorRevisionAtRead;
          return _AssistantServerPatch(
            content: recoverAuthoritativeState && !keepLocalContent
                ? assistant.content
                : null,
            followUps: nextFollowUps,
            statusHistory: nextStatusHistory,
            sources: nextSources,
            metadata: assistant.metadata,
            mergeMetadata: true,
            usage: effectiveUsage,
            output: recoverAuthoritativeState && !keepLocalContent
                ? assistant.output
                : null,
            // Persisted Open WebUI snapshots commonly omit the transient
            // streaming flag. During replay-gap recovery, preserve an active
            // local task until an explicit terminal marker or the normal
            // completion watchdog authoritatively settles it.
            isStreaming: recoverAuthoritativeState
                ? recoveredStreamingState
                : null,
            // The saved copy carries no relay: its error is read here, and
            // the same words keep the relay already recorded.
            error: adoptsError && assistant.error != null
                ? answerError(
                    assistant.error!.content,
                    recorded:
                        assistant.error!.relay ??
                        (current.error?.content == assistant.error!.content
                            ? current.error?.relay
                            : null),
                  )
                : null,
            clearError: adoptsError && assistant.error == null,
          );
        },
      );
    } catch (_) {
      // Best-effort refresh; ignore failures.
    } finally {
      refreshingSnapshot = false;
      if (queuedSnapshotRefresh && !isObsoleteStream) {
        final recoverQueuedAuthoritativeState =
            queuedAuthoritativeSnapshotRecovery;
        queuedSnapshotRefresh = false;
        queuedAuthoritativeSnapshotRecovery = false;
        unawaited(
          refreshConversationSnapshot(
            recoverAuthoritativeState: recoverQueuedAuthoritativeState,
          ),
        );
      }
    }
  }

  bool finishFromLocalState({
    required bool allowContentOnlyTerminal,
    bool allowAlreadyNonStreamingTerminal = true,
  }) {
    if (isObsoleteStream) {
      return false;
    }
    final msgs = getMessages();
    if (msgs.isEmpty || msgs.last.role != 'assistant') {
      return false;
    }

    final comparisonSnapshot = readLocalMessageComparisonSnapshot(msgs.last);
    final last = comparisonSnapshot.message;
    if (!last.isStreaming) {
      return allowAlreadyNonStreamingTerminal;
    }

    final hasNonTextTerminalArtifacts =
        (last.files?.isNotEmpty ?? false) ||
        (last.output?.isNotEmpty ?? false) ||
        (last.embeds?.isNotEmpty ?? false) ||
        last.codeExecutions.isNotEmpty ||
        last.sources.isNotEmpty;
    final hasTerminalState =
        allowContentOnlyTerminal &&
        (last.error != null ||
            comparisonSnapshot.comparisonContent.trim().isNotEmpty ||
            hasNonTextTerminalArtifacts);
    if (!hasTerminalState) {
      return false;
    }

    wrappedFinishStreaming();
    return true;
  }

  /// The parts of this reply a recovery poll compares to tell whether
  /// anything moved since the last one.
  String localRecoverySignature() {
    final messages = getMessages();
    if (messages.isEmpty || messages.last.role != 'assistant') return '';
    final comparisonSnapshot = readLocalMessageComparisonSnapshot(
      messages.last,
    );
    final last = comparisonSnapshot.message;
    return [
      comparisonSnapshot.comparisonContent.trim(),
      last.error?.content?.trim() ?? '',
      last.followUps.join('\u001f'),
      '${last.files?.length ?? 0}/${last.output?.length ?? 0}/'
          '${last.embeds?.length ?? 0}/${last.codeExecutions.length}/'
          '${last.sources.length}',
      last.usage?.toString() ?? '',
    ].join('\u0001');
  }

  /// Applies what a recovery poll found ([result] is null when it failed or
  /// found no message) and finishes the reply when that is allowed. Returns
  /// whether recovery has nothing left to do: the reply is finished, or the
  /// server says it is done.
  ///
  /// With [countStableSnapshots], polls that keep finding the same unfinished
  /// reply are counted, and [allowStableNonTerminalLocalFallback] lets the
  /// reply finish from local content once they reach the limit. With
  /// [allowLocalContentFallback] it finishes from local content whatever the
  /// poll found.
  bool settleTerminalRecoverySnapshot(
    _ServerMessageSnapshot? result, {
    required String source,
    required bool allowContentOnlyTerminal,
    bool allowLocalContentFallback = false,
    bool allowStableNonTerminalLocalFallback = false,
    bool countStableSnapshots = false,
  }) {
    var snapshotIndicatedDone = false;
    String? stabilitySignature;
    if (result != null) {
      snapshotIndicatedDone = result.isDone;
      final applied = applyServerContent(
        result.content,
        result.followUps,
        finishIfDone: true,
        isDone: result.isDone,
        source: source,
        output: result.output,
        errorContent: result.errorContent,
        errorRelay: result.errorRelay,
        errorRevisionAtRead: result.errorRevision,
      );
      if (applied) {
        syncImages();
      }
      if (hasFinished || isObsoleteStream) {
        return true;
      }
      if (!result.isDone && countStableSnapshots) {
        stabilitySignature = [
          result.content,
          result.followUps.join('\u001f'),
          result.errorContent ?? '',
          localRecoverySignature(),
        ].join('\u0001');
      }
    } else if (countStableSnapshots) {
      stabilitySignature = [
        'poll-missing',
        localRecoverySignature(),
      ].join('\u0001');
    }

    var allowStableNonTerminalLocalFinish = false;
    if (stabilitySignature == null) {
      resetTerminalCompletionRecoveryStability();
    } else {
      if (stabilitySignature == stableNonTerminalTerminalRecoverySignature) {
        stableNonTerminalTerminalRecoveryCount += 1;
      } else {
        stableNonTerminalTerminalRecoverySignature = stabilitySignature;
        stableNonTerminalTerminalRecoveryCount = 1;
      }
      allowStableNonTerminalLocalFinish =
          allowStableNonTerminalLocalFallback &&
          stableNonTerminalTerminalRecoveryCount >=
              _stableNonTerminalRecoveryLimit;
    }

    final shouldAllowLocalContentFallback =
        allowContentOnlyTerminal &&
        (allowLocalContentFallback ||
            snapshotIndicatedDone ||
            allowStableNonTerminalLocalFinish);
    if (finishFromLocalState(
      allowContentOnlyTerminal: shouldAllowLocalContentFallback,
      allowAlreadyNonStreamingTerminal:
          snapshotIndicatedDone || shouldAllowLocalContentFallback,
    )) {
      Future.microtask(refreshConversationSnapshot);
      return true;
    }
    return hasFinished || isObsoleteStream || snapshotIndicatedDone;
  }

  // `chat:active` false: the server's task for this chat is gone, so whatever
  // the reply shows now is all of it. A task-socket stream makes this poll
  // through its recovery controller instead.
  Future<void> recoverAfterChatInactive() async {
    const source = 'taskSocket inactive recovery';
    try {
      final result = await pollServerForMessage();
      if (hasFinished || isObsoleteStream) return;
      settleTerminalRecoverySnapshot(
        result,
        source: source,
        allowContentOnlyTerminal: true,
        allowLocalContentFallback: true,
      );
    } catch (e) {
      DebugLogger.log('$source failed: $e', scope: 'streaming/helper');
    }
  }

  // One poll for a missed done. Under the quiet policy only the server's own
  // done finishes the reply; once the server has ended it, stable snapshots
  // may finish it from what it shows, and after chat:active false whatever
  // it shows does. A failed request is reported back to be tried again,
  // except on the last attempt, which counts as a missed poll. Nothing is
  // applied, or bound, once something newer made the poll stale.
  Future<_RecoveryPollResult> pollForMissedDone(
    _RecoveryPoll poll, {
    required bool lastAttempt,
    required bool Function() isCurrent,
  }) async {
    final source = switch (poll) {
      _RecoveryPoll.quiet => 'taskSocket quiet-socket recovery',
      _RecoveryPoll.ended => 'taskSocket ended-reply recovery',
      _RecoveryPoll.chatInactive => 'taskSocket inactive recovery',
    };
    final ended = poll != _RecoveryPoll.quiet;
    DebugLogger.log(
      '$source: polling for a missed done',
      scope: 'streaming/helper',
    );
    _ServerMessageSnapshot? result;
    try {
      result = await pollServerForMessage(
        maxAttempts: 1,
        inferDoneFromMissingStreaming: ended,
        rethrowLastFailure: true,
        isCurrent: isCurrent,
      );
    } catch (_) {
      if (!lastAttempt) return _RecoveryPollResult.failed;
    }
    if (hasFinished || isObsoleteStream) return _RecoveryPollResult.finished;
    if (!isCurrent()) return _RecoveryPollResult.stillStreaming;
    final settled = poll == _RecoveryPoll.chatInactive
        ? settleTerminalRecoverySnapshot(
            result,
            source: source,
            allowContentOnlyTerminal: true,
            allowLocalContentFallback: true,
          )
        : settleTerminalRecoverySnapshot(
            result,
            source: source,
            allowContentOnlyTerminal: ended,
            allowStableNonTerminalLocalFallback: ended,
            countStableSnapshots: true,
          );
    return settled
        ? _RecoveryPollResult.finished
        : _RecoveryPollResult.stillStreaming;
  }

  // A connect can hand the socket a new session that no reconnect announces
  // (the network coming back in the background, say), so every transport
  // signal moves the stream and its handlers to the socket's session.
  void reconcileStreamSession() {
    final service = socketService;
    final chatId = activeConversationId;
    if (service == null ||
        !service.isConnected ||
        chatId == null ||
        chatId.isEmpty) {
      return;
    }
    final newSessionId = service.sessionId;
    if (newSessionId == null ||
        newSessionId.isEmpty ||
        newSessionId == currentStreamSessionId) {
      return;
    }
    currentStreamSessionId = newSessionId;
    service.updateSessionIdForConversation(chatId, newSessionId);
  }

  missedDoneRecovery = _MissedDoneRecovery(
    socketService: socketService,
    // Once done arrives nothing was missed; a blank reply's one-shot done
    // recovery takes over.
    mayRecover: () =>
        !hasFinished &&
        !completionDoneHandled &&
        !isObsoleteStream &&
        !localResourcesDisposed &&
        currentAssistantTargetId() == assistantMessageId,
    reconcileSession: reconcileStreamSession,
    poll: pollForMissedDone,
  );

  if (hasSocketSignals) {
    // Handle socket reconnection - update session IDs and check for missed events
    StreamSubscription<void>? reconnectSub;
    Timer? reconnectDelayTimer;

    reconnectSub = socketService.onReconnect.listen((_) {
      if (localResourcesDisposed) {
        return;
      }
      DebugLogger.log(
        'Socket reconnected - updating session ID',
        scope: 'streaming/helper',
      );

      final convId = activeConversationId;
      final temporaryChatId = convId != null && isTemporaryChat(convId)
          ? convId
          : null;
      // A task-socket stream's recovery makes the catch-up poll, so that it
      // overlaps no other and its retries wait while the socket is let go.
      if (session.transport == ChatCompletionTransport.taskSocket &&
          temporaryChatId == null) {
        missedDoneRecovery.noteReconnected();
        return;
      }
      // Moves the handlers to the new session (issue #172).
      missedDoneRecovery.noteTransportChanged();

      // Brief delay then check server for missed completion
      reconnectDelayTimer?.cancel();
      reconnectDelayTimer = Timer(const Duration(milliseconds: 500), () {
        if (localResourcesDisposed) {
          return;
        }
        final resumeSessionId = socketService.sessionId;
        // Wrap async work in unawaited to handle errors properly
        unawaited(
          _handleReconnectRecovery(
            hasFinished: () => hasFinished || isObsoleteStream,
            getMessages: getMessages,
            pollServerForMessage: temporaryChatId == null
                ? pollServerForMessage
                : ({bool inferDoneFromMissingStreaming = true}) async =>
                      resumeSessionId == null || resumeSessionId.isEmpty
                      ? null
                      : resumeTemporaryChatSnapshot(
                          temporaryChatId,
                          resumeSessionId,
                          sessionIsCurrent: () =>
                              socketService.isConnected &&
                              socketService.sessionId == resumeSessionId,
                        ),
            applyServerContent: applyServerContent,
            syncImages: syncImages,
          ),
        );
      });
    });

    addSocketSubscription(() {
      reconnectDelayTimer?.cancel();
      reconnectSub?.cancel();
    });
  }

  Timer? imageCollectionDebounce;
  String? pendingImageContent;
  String? pendingImageMessageId;
  String? pendingImageSignature;
  String? lastProcessedImageSignature;
  int imageCollectionRequestId = 0;

  void disposeSocketSubscriptions() {
    missedDoneRecovery.dispose();
    resetTerminalCompletionRecoveryStability();

    // Cancel HTTP subscription (if any — only taskSocket path creates one)
    final subscription = httpSubscription;
    httpSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }

    // Cancel socket subscriptions
    for (final dispose in socketSubscriptions) {
      try {
        dispose();
      } catch (_) {}
    }
    socketSubscriptions.clear();

    imageCollectionDebounce?.cancel();
    imageCollectionDebounce = null;
    pendingImageContent = null;
    pendingImageMessageId = null;
    pendingImageSignature = null;
    lastProcessedImageSignature = null;
    imageCollectionRequestId++;
  }

  disposeLocalStreamingResources = ({required bool abandonStream}) {
    // Navigation and explicit stop abandon this local projection. They do not
    // abort the server task; the transport-aware stop coordinator owns that
    // separate policy. Normal completion sets hasFinished before entering this
    // teardown and may still run its post-completion snapshot refresh.
    if (abandonStream) {
      isObsoleteStream = true;
      hasFinished = true;
      hasCompletedStreamingUi = true;
      completionDoneHandled = true;
      delayedDoneRecoveryTimer?.cancel();
      delayedDoneRecoveryTimer = null;
      delayedDoneRecoveryScheduled = false;
    }

    if (localResourcesDisposed) {
      return;
    }
    localResourcesDisposed = true;
    finishStructuredOutputProfile(abandoned: abandonStream);

    disposeSocketSubscriptions();
    pendingReasoningRefreshTimer?.cancel();
    pendingReasoningRefreshTimer = null;

    final controller = streamController;
    if (controller != null) {
      unawaited(controller.cancel().catchError((Object _) {}));
    }
    final ingressController = taskSocketIngressController;
    taskSocketIngressController = null;
    if (ingressController != null && !ingressController.isClosed) {
      unawaited(ingressController.close().catchError((Object _) {}));
    }

    api.clearStreamCancelToken(assistantMessageId);
    stopBackgroundExecution();
  };

  retireObsoleteStream = (String reason, {String? incomingMessageId}) {
    if (isObsoleteStream) {
      return;
    }
    isObsoleteStream = true;
    hasFinished = true;
    hasCompletedStreamingUi = true;

    DebugLogger.log(
      '$reason: retiring obsolete stream '
      '(assistant=$assistantMessageId, '
      'incoming=${incomingMessageId ?? '<none>'}, '
      'current=${currentAssistantTargetId() ?? '<none>'})',
      scope: 'streaming/helper',
    );

    disposeLocalStreamingResources(abandonStream: true);

    final abort = session.abort;
    if (abort != null) {
      unawaited(abort().catchError((Object _) {}));
    }

    try {
      onObsoleteStreamRetired?.call();
    } catch (_) {}
  };

  bool isSearching = false;

  void runPendingImageCollection() {
    if (localResourcesDisposed || isObsoleteStream) {
      return;
    }
    imageCollectionDebounce?.cancel();
    imageCollectionDebounce = null;

    final content = pendingImageContent;
    final targetMessageId = pendingImageMessageId;
    final signature = pendingImageSignature;
    if (content == null || targetMessageId == null || signature == null) {
      return;
    }

    pendingImageContent = null;
    pendingImageMessageId = null;
    pendingImageSignature = null;

    final requestId = ++imageCollectionRequestId;
    unawaited(
      workerManager
          .schedule<String, List<Map<String, dynamic>>>(
            _collectImageReferencesWorker,
            content,
            debugLabel: 'stream_collect_images',
          )
          .then((collected) {
            if (localResourcesDisposed || isObsoleteStream) {
              return;
            }
            if (requestId != imageCollectionRequestId) {
              return;
            }

            final currentMessages = getMessages();
            if (currentMessages.isEmpty) {
              return;
            }
            final last = currentMessages.last;
            if (last.id != targetMessageId || last.role != 'assistant') {
              return;
            }

            lastProcessedImageSignature = signature;

            if (collected.isEmpty) {
              return;
            }

            final existing = last.files ?? <Map<String, dynamic>>[];
            final seen = <String>{
              for (final f in existing)
                if (f['url'] is String) (f['url'] as String) else '',
            }..removeWhere((e) => e.isEmpty);

            final merged = <Map<String, dynamic>>[...existing];
            for (final f in collected) {
              final url = f['url'] as String?;
              if (url != null && url.isNotEmpty && !seen.contains(url)) {
                merged.add(_fileEntryFromUrl(url, sourceEntry: f));
                seen.add(url);
              }
            }

            if (merged.length != existing.length) {
              updateLastMessageWith((m) => m.copyWith(files: merged));
            }
          })
          .catchError((_) {}),
    );
  }

  updateImagesFromCurrentContent = () {
    if (localResourcesDisposed || isObsoleteStream) {
      return;
    }
    try {
      final msgs = getMessages();
      if (msgs.isEmpty || msgs.last.role != 'assistant') return;
      final last = msgs.last;
      final content = last.content;
      if (content.isEmpty) return;

      final targetMessageId = last.id;
      final signature =
          '$targetMessageId:${content.hashCode}:${content.length}';

      if (signature == lastProcessedImageSignature &&
          pendingImageSignature == null) {
        return;
      }
      if (signature == pendingImageSignature) {
        return;
      }

      pendingImageMessageId = targetMessageId;
      pendingImageContent = content;
      pendingImageSignature = signature;

      final shouldDelay = last.isStreaming;

      imageCollectionDebounce?.cancel();
      if (shouldDelay) {
        imageCollectionDebounce = Timer(
          const Duration(milliseconds: 200),
          runPendingImageCollection,
        );
      } else {
        runPendingImageCollection();
      }
    } catch (_) {}
  };

  // Bind the late reference now that updateImagesFromCurrentContent is defined
  syncImages = updateImagesFromCurrentContent;

  /// Sends the chatCompleted notification to the backend and processes any
  /// outlet-filter modifications returned by the server.
  ///
  /// Mirrors OpenWebUI's `chatCompletedHandler` in Chat.svelte:
  /// 1. POST to `/api/chat/completed` with the full message list
  /// 2. Merge any filter-modified messages back into local state
  ///
  /// Persisted chats intentionally avoid a follow-up full-history sync here.
  /// OpenWebUI 0.9.1+ already persists outlet changes server-side, and
  /// pushing the local buffer back can truncate chats when the client only
  /// has a partial history snapshot in memory.
  Future<void> sendChatCompletedAndSync() async {
    bool stillOwnsCompletionContext() =>
        !isObsoleteStream && (ownsStreamContext?.call() ?? true);

    if (!stillOwnsCompletionContext()) {
      return;
    }
    try {
      // Build message list for the completed notification
      final currentMessages = getMessages();
      final messagesForCompleted = currentMessages.map((m) {
        final msgMap = <String, dynamic>{
          'id': m.id,
          'role': m.role,
          'content': m.content,
          'timestamp': m.timestamp.millisecondsSinceEpoch ~/ 1000,
        };
        if (m.role == 'assistant' && m.usage != null) {
          msgMap['usage'] = m.usage;
        }
        if (m.sources.isNotEmpty) {
          msgMap['sources'] = m.sources.map((s) => s.toJson()).toList();
        }
        return msgMap;
      }).toList();

      // Message collection can invoke caller-owned state. Recheck immediately
      // before crossing the network boundary so an account/backend switch
      // cannot submit a stale completion in a replacement context.
      if (!stillOwnsCompletionContext()) {
        return;
      }

      // 1. Send chatCompleted and AWAIT the response (outlet filters may
      //    modify messages). OpenWebUI awaits this before saving.
      final completedResp = await api.sendChatCompleted(
        chatId: activeConversationId ?? '',
        messageId: assistantMessageId,
        messages: messagesForCompleted,
        model: modelId,
        modelItem: modelItem,
        sessionId: currentStreamSessionId,
        filterIds: filterIds,
        authSnapshot: chatCompletedAuthSnapshot,
      );
      if (!stillOwnsCompletionContext()) {
        return;
      }

      // 2. Apply outlet filter modifications if any.
      // OpenWebUI does a full object spread; we merge all returned fields.
      final modifiedMsgs = completedResp?['messages'];
      if (modifiedMsgs is List) {
        for (final msg in modifiedMsgs) {
          if (msg is! Map) continue;
          final id = msg['id']?.toString();
          if (id == null) continue;
          updateMessageById(id, (current) {
            if (msg['output'] is List ||
                (current.output?.isNotEmpty ?? false)) {
              return applyOpenWebUiOutletMessage(current, msg);
            }
            final newContent = msg['content']?.toString();
            if (newContent == null) return current;
            if (current.content == newContent) return current;
            // A server echo of the (possibly stale) payload we sent must not
            // truncate streamed content: compare answer bodies with rendered
            // semantic <details> stripped (attribute differences such as the
            // reasoning duration would otherwise defeat the prefix check),
            // and skip echoes that only differ by those wrappers or are a
            // strict prefix of the streamed body.
            final currentBody = stripRenderedSemanticDetails(current.content);
            final newBody = stripRenderedSemanticDetails(newContent);
            if (newBody == currentBody) return current;
            if (isStaleServerPrefix(
              localBody: currentBody,
              serverBody: newBody,
            )) {
              return current;
            }
            // Preserve original content before filter modification
            final meta = <String, dynamic>{
              ...?current.metadata,
              'originalContent': current.content,
            };
            return current.copyWith(content: newContent, metadata: meta);
          });
        }
      }
    } catch (e, st) {
      DebugLogger.error(
        'chat completion sync failed',
        error: e,
        stackTrace: st,
        scope: 'chat/streaming',
      );
    }
  }

  Future<void> ensureChatCompletedSynced() {
    return chatCompletedSyncFuture ??= sendChatCompletedAndSync();
  }

  void schedulePostCompletionSnapshotRefresh() {
    if (postCompletionSnapshotRefreshScheduled ||
        isTemporaryChat(activeConversationId)) {
      return;
    }
    postCompletionSnapshotRefreshScheduled = true;
    unawaited(
      ensureChatCompletedSynced()
          .then((_) => refreshConversationSnapshot())
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'post-completion-refresh-failed',
              error: error,
              stackTrace: stackTrace,
              scope: 'chat/streaming',
            );
          }),
    );
  }

  List<ChatStatusUpdate> mergeStatusHistory(
    List<ChatStatusUpdate> existing,
    ChatStatusUpdate update,
  ) {
    final withTimestamp = update.occurredAt == null
        ? update.copyWith(occurredAt: DateTime.now())
        : update;
    if (existing.isNotEmpty) {
      final last = existing.last;
      if (_statusUpdatesEquivalent(last, withTimestamp)) {
        return existing;
      }
      final sameAction =
          last.action != null && last.action == withTimestamp.action;
      final sameDescription =
          (withTimestamp.description?.isNotEmpty ?? false) &&
          withTimestamp.description == last.description;
      if (sameAction && sameDescription) {
        final history = [...existing];
        history[history.length - 1] = withTimestamp;
        return history;
      }
    }
    return [...existing, withTimestamp];
  }

  void applyMergedStatusUpdate({
    required String targetId,
    required ChatStatusUpdate statusUpdate,
    dynamic metadataStatus,
    bool storeMetadataStatus = false,
  }) {
    applyAssistantServerPatch(
      targetId: targetId,
      buildPatch: (current) {
        final mergedStatusHistory = mergeStatusHistory(
          current.statusHistory,
          statusUpdate,
        );
        return _AssistantServerPatch(
          statusHistory: mergedStatusHistory,
          metadata: storeMetadataStatus ? {'status': metadataStatus} : null,
          mergeMetadata: storeMetadataStatus,
        );
      },
    );
  }

  /// A `context_compaction` event that carries the summary: Open WebUI
  /// stored it on the checkpoint message, which shows it too.
  void applyCompactionSummary(Map<String, dynamic> payload) {
    final checkpoint = payload['checkpoint_message_id'];
    final summary = payload['context_summary'];
    if (checkpoint is String &&
        summary is String &&
        summary.trim().isNotEmpty) {
      updateMessageById(
        checkpoint,
        (message) => message.copyWith(contextSummary: summary),
      );
    }
  }

  bool handleHttpStreamEventFastPath({
    required String type,
    required Object? data,
  }) {
    final payload = _asStringMap(data);
    switch (type) {
      case 'chat:message:delta':
      case 'message':
      case 'event:message:delta':
        final content = payload?['content']?.toString() ?? '';
        if (content.isNotEmpty) {
          appendVisibleAssistantText(content);
        }
        return true;

      case 'chat:message':
      case 'replace':
        final content = payload?['content']?.toString() ?? '';
        if (content.isNotEmpty) {
          replaceVisibleAssistantSnapshot(content);
        }
        return true;

      case 'status':
      case 'context_compaction':
        if (payload == null) {
          return false;
        }
        final statusUpdate = ChatStatusUpdate.fromJson(payload);
        applyMergedStatusUpdate(
          targetId: assistantMessageId,
          statusUpdate: statusUpdate,
          metadataStatus: statusUpdate.toJson(),
          storeMetadataStatus: true,
        );
        if (type == 'context_compaction') applyCompactionSummary(payload);
        return true;

      case 'event:status':
        if (payload == null) {
          return false;
        }
        final statusText = payload['status']?.toString() ?? '';
        final statusUpdate = ChatStatusUpdate.fromJson(payload);
        applyMergedStatusUpdate(
          targetId: assistantMessageId,
          statusUpdate: statusUpdate,
          metadataStatus: statusText,
          storeMetadataStatus: statusText.isNotEmpty,
        );
        return true;
    }
    return false;
  }

  bool scheduleDelayedDoneRecovery({required bool finishAfterRecovery}) {
    final chatId = activeConversationId;
    if (chatId == null || chatId.isEmpty || isTemporaryChat(chatId)) {
      return false;
    }
    if (delayedDoneRecoveryScheduled) {
      return true;
    }
    delayedDoneRecoveryScheduled = true;

    delayedDoneRecoveryTimer = Timer(const Duration(seconds: 2), () {
      delayedDoneRecoveryTimer = null;
      unawaited(() async {
        try {
          // A missed-done poll from before done may still be out.
          await missedDoneRecovery.idle;
          if (isObsoleteStream) {
            return;
          }
          final result = await pollServerForMessage();
          if (!isObsoleteStream) {
            if (result != null) {
              applyServerContent(
                result.content,
                result.followUps,
                finishIfDone: false,
                isDone: result.isDone,
                source: 'done recovery',
                output: result.output,
                errorContent: result.errorContent,
                errorRelay: result.errorRelay,
                errorRevisionAtRead: result.errorRevision,
              );
            }
            await refreshConversationSnapshot();
          }
        } catch (e) {
          DebugLogger.log(
            'Server recovery failed: $e',
            scope: 'streaming/helper',
          );
        } finally {
          delayedDoneRecoveryScheduled = false;
          if (finishAfterRecovery &&
              !isObsoleteStream &&
              currentAssistantTargetId() == assistantMessageId) {
            // Paired sidebar-spinner removal, mirroring the synchronous done
            // path: this branch finalizes via wrappedFinishStreaming() after the
            // early return at the top of handleCompletionDone, so without this
            // the `generating` indicator would strand on the delayed-recovery
            // path.
            if (activeConversationId != null &&
                activeConversationId.isNotEmpty) {
              onChatActiveChanged?.call(activeConversationId, false);
            }
            wrappedFinishStreaming();
          }
        }
      }());
    });

    return true;
  }

  void handleCompletionDone({
    String? doneTitle,
    bool allowEmptyContentRecovery = false,
    bool refreshSnapshotAfterCompleted = false,
  }) {
    if (hasFinished) {
      return;
    }
    if (completionDoneHandled) {
      if (refreshSnapshotAfterCompleted) {
        schedulePostCompletionSnapshotRefresh();
      }
      return;
    }
    completionDoneHandled = true;

    if (doneTitle != null && doneTitle.isNotEmpty) {
      onChatTitleUpdated?.call(doneTitle);
    }

    // Fold the streamed buffer into message state BEFORE building the
    // /api/chat/completed payload. The buffer is not periodically synced into
    // the notifier, so without this the payload carries a stale prefix of a
    // long response — and the server's echo of that payload then truncates
    // the full content when merged back (the HTTP/SSE transport reaches here
    // without any earlier terminal flush). The projector must materialize its
    // exact terminal render first for the same reason: a deferred projection
    // leaves the visible content up to ~50% behind the logical content.
    flushRawReasoningTags();
    finalizeStreamingReasoning();
    finalizeStructuredOutputProjection();
    flushStreamingBuffer();

    try {
      if (!isTemporaryChat(activeConversationId)) {
        final completed = ensureChatCompletedSynced();
        if (refreshSnapshotAfterCompleted) {
          schedulePostCompletionSnapshotRefresh();
        } else {
          unawaited(completed);
        }
      }
    } catch (_) {
      // Non-critical - continue if sync fails
    }

    final msgs = getMessages();
    if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
      final comparisonSnapshot = readLocalMessageComparisonSnapshot(msgs.last);
      final last = comparisonSnapshot.message;
      final lastContent = comparisonSnapshot.comparisonContent.trim();
      final hasNonTextArtifacts =
          (last.files?.isNotEmpty ?? false) ||
          (last.output?.isNotEmpty ?? false) ||
          (last.embeds?.isNotEmpty ?? false) ||
          last.codeExecutions.isNotEmpty ||
          last.sources.isNotEmpty;
      DebugLogger.log(
        // Content audit: on a healthy completion these lengths agree (modulo
        // details wrappers). message < rendered pinpoints a lost flush;
        // rendered < plain pinpoints an unrepaired deferred projection.
        'Done signal received: content length=${lastContent.length} '
        'rendered=${renderedStreamingContent.length} '
        'plain=${plainStreamingContent.length}',
        scope: 'streaming/helper',
      );
      if (allowEmptyContentRecovery &&
          (lastContent.isEmpty || renderedFromStructuredOutput) &&
          last.error == null) {
        // Non-text artifacts can arrive before the final persisted answer text.
        // Only keep the UI open when the reply is otherwise blank; when files,
        // citations, or structured output are already present, finish now and
        // backfill any late text/error in the background.
        final waitingForRecovery = lastContent.isEmpty && !hasNonTextArtifacts;
        if (scheduleDelayedDoneRecovery(
          finishAfterRecovery: waitingForRecovery,
        )) {
          if (waitingForRecovery) {
            return;
          }
        }
      }
    }

    // Paired removal so the sidebar `generating` spinner clears on a normal
    // success finalize even if the backend's `chat:active{false}` is dropped or
    // late (it only fires when the LAST task for the chat finishes). Keeps the
    // success path symmetric with the cancel + error branches and mirrors the
    // optimistic START at the completion-POST dispatch site.
    if (activeConversationId != null && activeConversationId.isNotEmpty) {
      onChatActiveChanged?.call(activeConversationId, false);
    }

    wrappedFinishStreaming();
  }

  void chatHandler(
    Map<String, dynamic> ev,
    void Function(dynamic response)? ack,
  ) {
    try {
      if (localResourcesDisposed) {
        return;
      }
      final data = ev['data'];
      if (data == null) return;
      final type = data['type'];

      final payload = data['data'];
      // Read ids the same way SocketService delivers them — envelope level OR
      // nested under data / data.data — so a nested message_id still binds and
      // a nested chat_id can't bypass the chat-scope guard below.
      final messageId = extractEventMessageId(ev);
      final incomingSessionId = extractEventSessionId(ev);

      // Chat-scope guard: on the shared user socket, an event for a different
      // chat must never bind to or write this stream's message (critical for
      // resume, where session matching is permissive and a foreign message_id
      // may bind). Events with no chat_id fall through to message-level checks.
      final eventChatId = extractEventChatId(ev);
      if (eventChatId != null &&
          eventChatId.isNotEmpty &&
          activeConversationId != null &&
          activeConversationId.isNotEmpty &&
          eventChatId != activeConversationId) {
        return;
      }
      // Another message streaming in the same chat must not hold off this
      // one's recovery.
      if (socketEventIsForThisReply(ev)) missedDoneRecovery.noteActivity();

      if (isObsoleteStream) {
        return;
      }
      if (streamHasBeenSuperseded()) {
        retireObsoleteStream(
          'Superseded by socket event ${type ?? 'unknown'}',
          incomingMessageId: messageId,
        );
        return;
      }

      if (kSocketVerboseLogging && payload is Map) {
        DebugLogger.log(
          'socket delta type=$type session=$currentStreamSessionId '
          'message=$messageId keys=${payload.keys.toList()}',
          scope: 'socket/chat',
        );
      }

      // Open WebUI 0.13.5 names these `machine:*`; they reach the handlers
      // under their earlier `terminal:*` names.
      if (type is String &&
          (type.startsWith('terminal:') || type.startsWith('machine:')) &&
          payload is Map) {
        if (resolveTargetMessageIdForStream(
              messageId,
              eventType: type,
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            ) ==
            null) {
          return;
        }
        onTerminalEvent?.call(
          type.startsWith('machine:')
              ? 'terminal:${type.substring('machine:'.length)}'
              : type,
          Map<String, dynamic>.from(payload),
        );
        return;
      }

      if (type == 'response:completion' && payload is Map) {
        // Open WebUI 0.11 streams socket-bound completions token by token as
        // Responses-style events instead of cumulative `chat:completion`
        // snapshots, so reasoning and text only reached the message through
        // the final snapshot.
        final responseTargetId = resolveTargetMessageIdForStream(
          messageId,
          eventType: 'response:completion',
          incomingSessionId: incomingSessionId,
          allowBindingForeignMessage: true,
        );
        if (responseTargetId == null) return;
        applyResponseStreamEvent(payload, targetId: responseTargetId);
        return;
      }

      if (type == 'chat:completion' && payload != null) {
        if (payload is Map<String, dynamic>) {
          final completionTargetId = resolveTargetMessageIdForStream(
            messageId,
            eventType: 'chat:completion',
            incomingSessionId: incomingSessionId,
            allowBindingForeignMessage: true,
          );
          if (completionTargetId == null) return;
          String? terminalFinishReason;
          final selectedModelId = payload['selected_model_id']?.toString();
          final usageData = payload['usage'];
          final usagePatch = usageData is Map && usageData.isNotEmpty
              ? Map<String, dynamic>.from(usageData)
              : null;
          final hasOutputSnapshot = payload['output'] is List;
          var normalizedOutputItems = _normalizeJsonMapList(payload['output']);
          if (hasOutputSnapshot) {
            normalizedOutputItems = mergeOpenWebUIReasoningTiming(
              latestResponseOutputItems,
              normalizedOutputItems,
            );
            latestResponseOutputItems = normalizedOutputItems;
          }
          final outputBlocks = normalizedOutputItems.isEmpty
              ? const <StructuredOutputBlock>[]
              : parseOpenWebUIStructuredOutput(normalizedOutputItems);
          final rawSources = payload['sources'] ?? payload['citations'];
          final normalizedSources = _normalizeSourcesPayload(rawSources);
          final parsedSources =
              normalizedSources == null || normalizedSources.isEmpty
              ? const <ChatSourceReference>[]
              : parseOpenWebUISourceList(normalizedSources);
          final metadataPatch =
              selectedModelId != null && selectedModelId.isNotEmpty
              ? <String, dynamic>{
                  'selectedModelId': selectedModelId,
                  'arena': true,
                }
              : null;
          if ((hasOutputSnapshot ||
              metadataPatch != null ||
              usagePatch != null ||
              parsedSources.isNotEmpty)) {
            applyAssistantServerPatch(
              targetId: completionTargetId,
              buildPatch: (current) => _AssistantServerPatch(
                output: hasOutputSnapshot ? normalizedOutputItems : null,
                metadata: metadataPatch,
                mergeMetadata: metadataPatch != null,
                usage: usagePatch,
                sources: parsedSources.isEmpty
                    ? null
                    : _mergeSourceReferences(
                        existing: current.sources,
                        incoming: parsedSources,
                      ),
              ),
            );
          }
          if (!hasOutputSnapshot && payload.containsKey('tool_calls')) {
            handleStreamingToolCallStatuses(payload['tool_calls']);
          }
          if (payload.containsKey('choices')) {
            final choices = payload['choices'];
            if (choices is List && choices.isNotEmpty) {
              final choice = choices.first;
              final delta = choice is Map ? choice['delta'] : null;
              final finishReason = choice is Map
                  ? choice['finish_reason']?.toString()
                  : null;
              if (isTerminalFinishReason(finishReason)) {
                terminalFinishReason = finishReason;
              }
              final message = choice is Map ? choice['message'] : null;
              final messageContent = message is Map ? message['content'] : null;
              if (!hasOutputSnapshot &&
                  messageContent is String &&
                  messageContent.isNotEmpty) {
                appendVisibleAssistantText(messageContent);
              } else if (delta is Map) {
                if (!hasOutputSnapshot && delta.containsKey('tool_calls')) {
                  handleStreamingToolCallStatuses(delta['tool_calls']);
                }
                // Upstream contract (Chat.svelte): a frame carrying an
                // `output` snapshot supersedes its own delta/content — the
                // snapshot already contains the delta's text, so applying
                // both duplicates it.
                if (!hasOutputSnapshot) {
                  handleStreamingChoiceDelta(delta);
                }
              }
            }
          }
          if (!hasOutputSnapshot && payload.containsKey('content')) {
            final raw = payload['content']?.toString() ?? '';
            if (raw.isNotEmpty) replaceVisibleAssistantSnapshot(raw);
          }
          if (hasOutputSnapshot) {
            replaceVisibleAssistantStructuredOutput(outputBlocks);
          }

          if (terminalFinishReason != null && !hasFinished) {
            flushStreamingBuffer();
            final msgs = getMessages();
            if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
              final last = msgs.last;
              final hasTerminalContent =
                  last.content.trim().isNotEmpty ||
                  last.error != null ||
                  (last.files?.isNotEmpty ?? false) ||
                  last.codeExecutions.isNotEmpty ||
                  last.sources.isNotEmpty;
              if (hasTerminalContent) {
                DebugLogger.log(
                  'Terminal finish_reason=$terminalFinishReason '
                  '- settling visible content until done',
                  scope: 'streaming/helper',
                );
                settleVisibleStreamingContent();
              }
            }
            // A blank reply has ended too. Recovery then waits for the
            // server's answer rather than finishing it empty.
            missedDoneRecovery.noteServerEnded();
            startMissedDoneRecovery();
          }
          if (payload['done'] == true) {
            handleCompletionDone(
              doneTitle: payload['title'] is String
                  ? payload['title'] as String
                  : null,
              allowEmptyContentRecovery: true,
            );
          }
        }
      } else if ((type == 'status' || type == 'context_compaction') &&
          payload != null) {
        final statusMap = _asStringMap(payload);
        final targetId = resolveTargetMessageIdForStream(
          messageId,
          eventType: type.toString(),
          incomingSessionId: incomingSessionId,
          allowBindingForeignMessage: true,
        );
        if (statusMap != null && targetId != null) {
          try {
            final statusUpdate = ChatStatusUpdate.fromJson(statusMap);
            applyMergedStatusUpdate(
              targetId: targetId,
              statusUpdate: statusUpdate,
              metadataStatus: statusUpdate.toJson(),
              storeMetadataStatus: true,
            );
          } catch (_) {}
          if (type == 'context_compaction') applyCompactionSummary(statusMap);
        }
      } else if (type == 'chat:tasks:cancel' || type == 'chat:runs:cancel') {
        // Open WebUI 0.14.0 names it `chat:runs:cancel`.
        final targetId = resolveTargetMessageIdForStream(
          messageId,
          eventType: 'chat:tasks:cancel',
          incomingSessionId: incomingSessionId,
          allowBindingForeignMessage: true,
        );
        if (targetId == null) {
          return;
        }
        final cancelOutput = payload is Map ? payload['output'] : null;
        if (cancelOutput is List) {
          latestResponseOutputItems = mergeOpenWebUIReasoningTiming(
            latestResponseOutputItems,
            _normalizeJsonMapList(cancelOutput),
          );
          replaceVisibleAssistantStructuredOutput(
            parseOpenWebUIStructuredOutput(latestResponseOutputItems),
          );
        }
        applyAssistantServerPatch(
          targetId: targetId,
          buildPatch: (_) => _AssistantServerPatch(
            output: cancelOutput is List ? latestResponseOutputItems : null,
            metadata: {'tasksCancelled': true},
            mergeMetadata: true,
            isStreaming: false,
          ),
        );
        // Paired removal so the sidebar `generating` spinner clears on a
        // stop/cancel even if the backend's `chat:active{false}` is dropped
        // (it only fires when the LAST task for the chat finishes). Mirrors the
        // optimistic START at the completion-POST dispatch site.
        if (activeConversationId != null && activeConversationId.isNotEmpty) {
          onChatActiveChanged?.call(activeConversationId, false);
        }
        disposeSocketSubscriptions();
        wrappedFinishStreaming();
      } else if (type == 'chat:message:follow_ups' && payload != null) {
        DebugLogger.log('Received follow-ups event', scope: 'streaming/helper');
        final followMap = _asStringMap(payload);
        if (followMap != null) {
          final followUpsRaw =
              followMap['follow_ups'] ?? followMap['followUps'];
          final suggestions = _parseFollowUpsField(followUpsRaw);
          final targetId = resolveTargetMessageIdForStream(
            messageId,
            eventType: 'chat:message:follow_ups',
            incomingSessionId: incomingSessionId,
            allowBindingForeignMessage: true,
          );
          DebugLogger.log(
            'Follow-ups: ${suggestions.length} suggestions for message $targetId',
            scope: 'streaming/helper',
          );
          if (targetId != null) {
            applyAssistantServerPatch(
              targetId: targetId,
              buildPatch: (_) {
                return _AssistantServerPatch(
                  followUps: suggestions,
                  metadata: {'followUps': suggestions},
                  mergeMetadata: true,
                );
              },
            );
            DebugLogger.log(
              'Follow-ups set successfully',
              scope: 'streaming/helper',
            );

            // OpenWebUI persists follow-ups server-side. Avoid writing the
            // entire local chat history back here because the local buffer may
            // still be incomplete for large persisted conversations.
          } else {
            final isForeignSession =
                incomingSessionId != null &&
                incomingSessionId.isNotEmpty &&
                !matchesCurrentStreamSession(incomingSessionId);
            final isUnexpectedMessage =
                messageId != null &&
                messageId.isNotEmpty &&
                messageId != assistantMessageId &&
                messageId != boundRemoteMessageId;
            if (isForeignSession && isUnexpectedMessage) {
              retireObsoleteStream(
                'Foreign-session follow-ups superseded local stream',
                incomingMessageId: messageId,
              );
              return;
            }
            DebugLogger.log(
              'Follow-ups: targetId is null',
              scope: 'streaming/helper',
            );
          }
        } else {
          DebugLogger.log(
            'Follow-ups: failed to parse payload',
            scope: 'streaming/helper',
          );
        }
      } else if (type == 'chat:title' && payload != null) {
        final title = payload.toString();
        if (title.isNotEmpty) {
          onChatTitleUpdated?.call(title);
        }
      } else if (type == 'chat:tags') {
        onChatTagsUpdated?.call();
      } else if ((type == 'source' || type == 'citation') && payload != null) {
        final map = _asStringMap(payload);
        if (map != null) {
          if (map['type']?.toString() == 'code_execution') {
            try {
              final exec = ChatCodeExecution.fromJson(map);
              final targetId = resolveTargetMessageIdForStream(
                messageId,
                eventType: type.toString(),
                incomingSessionId: incomingSessionId,
                allowBindingForeignMessage: true,
              );
              if (targetId != null) {
                upsertCodeExecution(targetId, exec);
              }
            } catch (_) {}
          } else {
            try {
              final sources = parseOpenWebUISourceList([map]);
              if (sources.isNotEmpty) {
                final targetId = resolveTargetMessageIdForStream(
                  messageId,
                  eventType: type.toString(),
                  incomingSessionId: incomingSessionId,
                  allowBindingForeignMessage: true,
                );
                if (targetId != null) {
                  applyAssistantServerPatch(
                    targetId: targetId,
                    buildPatch: (current) => _AssistantServerPatch(
                      sources: _mergeSourceReferences(
                        existing: current.sources,
                        incoming: sources,
                      ),
                    ),
                  );
                }
              }
            } catch (_) {}
          }
        }
      } else if (type == 'notification' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        final map = _asStringMap(payload);
        if (map != null) {
          final notifType = map['type']?.toString() ?? 'info';
          final content = map['content']?.toString() ?? '';
          uiRequests.notify(_noticeLevel(notifType), content);
        }
      } else if (type == 'request:user_input' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        if (ack != null) {
          final map = _asStringMap(payload);
          if (map == null) {
            ack(const <String, dynamic>{
              'error': 'Invalid user input request.',
            });
          } else if (onInteractivePrompt != null) {
            onInteractivePrompt(type.toString(), map, ack);
          } else {
            ack(const <String, dynamic>{
              'error': 'User input is not available.',
            });
          }
        }
      } else if (type == 'request:elicitation' && payload != null) {
        // Reaches a stream only where the host draws the form
        // (`SocketService.answersElicitation`); otherwise the socket has
        // already declined it. The form belongs to the answer whose tool
        // asked, named by its id or the server id this stream has bound:
        // Compare's other answers share the chat and the session.
        if (!socketEventIsForThisReply(ev)) {
          return;
        }
        if (ack != null) {
          final map = _asStringMap(payload);
          SocketService.markInteractionTaken(ev);
          if (map != null && onInteractivePrompt != null) {
            onInteractivePrompt(type.toString(), map, ack);
          } else {
            ack(const <String, dynamic>{'action': 'cancel'});
          }
        }
      } else if (type == 'request:interaction:done' && payload != null) {
        if (!socketEventIsForThisReply(ev)) {
          return;
        }
        final map = _asStringMap(payload);
        if (map != null) {
          onInteractivePrompt?.call(type.toString(), map, (_) {});
        }
      } else if (type == 'confirmation' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        if (ack != null) {
          final map = _asStringMap(payload);
          if (map != null) {
            if (onInteractivePrompt != null) {
              onInteractivePrompt(type.toString(), map, ack);
            } else {
              () async {
                final text = openWebUiConfirmationText(map);
                final confirmed = await uiRequests.confirm(
                  title: text.title.isEmpty ? 'Confirm' : text.title,
                  message: text.message,
                  confirmLabel: map['confirm_text']?.toString(),
                  cancelLabel: map['cancel_text']?.toString(),
                );
                try {
                  ack(confirmed);
                } catch (_) {}
              }();
            }
          } else {
            ack(false);
          }
        }
      } else if (type == 'input' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        if (ack != null) {
          final map = _asStringMap(payload);
          if (map != null) {
            final input = _asStringMap(map['input']);
            final rawOptions = input?['options'] ?? map['options'];
            () async {
              final response = await uiRequests.promptForText(
                title: map['title']?.toString() ?? 'Input Required',
                message: map['message']?.toString() ?? '',
                placeholder: map['placeholder']?.toString(),
                initialValue: map['value']?.toString(),
                inputType: switch ((input?['type'] ?? map['type'])
                    ?.toString()) {
                  'password' => UiTextInputType.password,
                  'select' => UiTextInputType.select,
                  _ => UiTextInputType.text,
                },
                options: [
                  for (final option
                      in rawOptions is List ? rawOptions : const [])
                    if (option is String)
                      UiSelectOption(value: option, label: option)
                    else if (option is Map && option['value'] is String)
                      UiSelectOption(
                        value: option['value'] as String,
                        label: (option['label'] ?? option['value']).toString(),
                      ),
                ],
                confirmLabel: map['confirm_text']?.toString(),
                cancelLabel: map['cancel_text']?.toString(),
              );
              try {
                ack(response);
              } catch (_) {}
            }();
          } else {
            ack(null);
          }
        }
      } else if (type == 'chat:message:error' && payload != null) {
        // Server reports an error for the current assistant message
        try {
          final targetId = resolveTargetMessageIdForStream(
            messageId,
            eventType: 'chat:message:error',
            incomingSessionId: incomingSessionId,
            allowBindingForeignMessage: true,
          );
          if (targetId == null) {
            return;
          }
          dynamic err = payload is Map ? payload['error'] : null;
          String errorContent = '';
          if (err is Map) {
            final c = err['content'];
            if (c is String) {
              errorContent = c;
            } else if (c != null) {
              errorContent = c.toString();
            }
          } else if (err is String) {
            errorContent = err;
          } else if (payload is Map && payload['message'] is String) {
            errorContent = payload['message'];
          }
          // Set the error field on the message for proper OpenWebUI round-trip
          // Also drop search-only status rows so the error feels cleaner
          updateMessageById(targetId, (message) {
            final filtered = message.statusHistory
                .where((status) => status.action != 'knowledge_search')
                .toList(growable: false);
            final error = answerError(
              errorContent.isNotEmpty ? errorContent : null,
              raw: err ?? payload,
            );
            if (error != message.error) errorRevision++;
            return message.copyWith(
              error: error,
              statusHistory: filtered,
              metadata: {
                ...?message.metadata,
                'openwebuiRecoverableError':
                    payload is! Map || payload['done'] != true,
              },
            );
          });
        } catch (_) {}
        // Tool setup can report a recoverable error and continue generation.
        // Only an explicit terminal error ends the response in Open WebUI.
        if (payload is Map && payload['done'] == true) {
          if (activeConversationId != null && activeConversationId.isNotEmpty) {
            onChatActiveChanged?.call(activeConversationId, false);
          }
          wrappedFinishStreaming();
        }
      } else if ((type == 'chat:message:delta' || type == 'message') &&
          payload != null) {
        if (resolveTargetMessageIdForStream(
              messageId,
              eventType: type.toString(),
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            ) !=
            null) {
          final content = payload['content']?.toString() ?? '';
          if (content.isNotEmpty) {
            appendVisibleAssistantText(content);
          }
        }
      } else if ((type == 'chat:message' || type == 'replace') &&
          payload != null) {
        if (resolveTargetMessageIdForStream(
              messageId,
              eventType: type.toString(),
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            ) !=
            null) {
          final content = payload['content']?.toString() ?? '';
          if (content.isNotEmpty) {
            replaceVisibleAssistantSnapshot(content);
          }
        }
      } else if ((type == 'chat:message:files') && payload != null) {
        // Alias for files event used by web client
        try {
          final targetId = resolveTargetMessageIdForStream(
            messageId,
            eventType: 'chat:message:files',
            incomingSessionId: incomingSessionId,
            allowBindingForeignMessage: true,
          );
          if (targetId == null) {
            return;
          }
          final files = _extractFilesFromResult(payload['files'] ?? payload);
          final msgs = getMessages();
          ChatMessage? target;
          for (final message in msgs) {
            if (message.id == targetId) {
              target = message;
              break;
            }
          }
          if (target != null && target.role == 'assistant') {
            final merged = _mergeNormalizedFiles(
              incoming: files,
              existing: target.files ?? <Map<String, dynamic>>[],
            );
            if (merged != null) {
              applyAssistantServerPatch(
                targetId: targetId,
                buildPatch: (_) => _AssistantServerPatch(files: merged),
              );
            }
          }
        } catch (_) {}
      } else if ((type == 'chat:message:embeds' || type == 'embeds') &&
          payload != null) {
        // Rich UI embed objects attached to this message (e.g. HTML tool
        // results). Mirrors OpenWebUI's Chat.svelte handler.
        try {
          final rawEmbeds = payload is Map ? payload['embeds'] : payload;
          final shouldReplaceEmbeds = rawEmbeds is List;
          final embeds = normalizeEmbedList(rawEmbeds);
          if (shouldReplaceEmbeds || embeds.isNotEmpty) {
            final targetId = resolveTargetMessageIdForStream(
              messageId,
              eventType: 'chat:message:embeds',
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            );
            if (targetId != null) {
              applyAssistantServerPatch(
                targetId: targetId,
                buildPatch: (_) => _AssistantServerPatch(embeds: embeds),
              );
            }
          }
        } catch (_) {}
      } else if (type == 'chat:message:favorite' && payload != null) {
        // Favorite/unfavorite toggle from the server.
        try {
          final favorite = payload['favorite'];
          if (favorite is bool) {
            final targetId = resolveTargetMessageIdForStream(
              messageId,
              eventType: 'chat:message:favorite',
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            );
            if (targetId != null) {
              updateMessageById(targetId, (current) {
                return current.copyWith(
                  metadata: {...?current.metadata, 'favorite': favorite},
                );
              });
            }
          }
        } catch (_) {}
      } else if (type == 'chat:active' && payload != null) {
        // Task lifecycle indicator: {active: true} when a background task
        // starts and {active: false} when it completes. Used by the sidebar
        // in OpenWebUI to show activity indicators.
        // We propagate via onChatActiveChanged if provided.
        try {
          final active = payload['active'];
          if (active is bool) {
            if (!matchesCurrentStreamSession(incomingSessionId)) {
              return;
            }
            onChatActiveChanged?.call(activeConversationId, active);
            if (!active && !hasFinished) {
              if (session.transport == ChatCompletionTransport.taskSocket) {
                missedDoneRecovery.noteChatInactive();
                startMissedDoneRecovery();
              } else {
                unawaited(recoverAfterChatInactive());
              }
            }
          }
        } catch (_) {}
      } else if (type == 'execute:tool' && payload != null) {
        // Show an executing tile immediately; also surface any inline files/result
        try {
          if (resolveTargetMessageIdForStream(
                messageId,
                eventType: 'execute:tool',
                incomingSessionId: incomingSessionId,
                allowBindingForeignMessage: true,
              ) ==
              null) {
            return;
          }
          final name = payload['name']?.toString() ?? 'tool';
          handleToolCallStatus(name);
          try {
            final filesA = _extractFilesFromResult(payload['files']);
            final filesB = _extractFilesFromResult(payload['result']);
            final all = [...filesA, ...filesB];
            if (all.isNotEmpty) {
              final msgs = getMessages();
              if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
                final existing = msgs.last.files ?? <Map<String, dynamic>>[];
                final seen = <String>{
                  for (final f in existing)
                    if (f['url'] is String) (f['url'] as String) else '',
                }..removeWhere((e) => e.isEmpty);
                final merged = <Map<String, dynamic>>[...existing];
                for (final f in all) {
                  final url = f['url'] as String?;
                  if (url != null && url.isNotEmpty && !seen.contains(url)) {
                    merged.add(_fileEntryFromUrl(url, sourceEntry: f));
                    seen.add(url);
                  }
                }
                if (merged.length != existing.length) {
                  updateLastMessageWith((m) => m.copyWith(files: merged));
                }
              }
            }
          } catch (_) {}
        } catch (_) {}
      } else if (type == 'files' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        // Handle raw files event (image generation results)
        try {
          final files = _extractFilesFromResult(payload);
          final msgs = getMessages();
          if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
            final merged = _mergeNormalizedFiles(
              incoming: files,
              existing: msgs.last.files ?? <Map<String, dynamic>>[],
            );
            if (merged != null) {
              updateLastMessageWith((m) => m.copyWith(files: merged));
            }
          }
        } catch (_) {}
      } else if (type == 'event:status' && payload != null) {
        final map = _asStringMap(payload);
        final targetId = resolveTargetMessageIdForStream(
          messageId,
          eventType: 'event:status',
          incomingSessionId: incomingSessionId,
          allowBindingForeignMessage: true,
        );
        if (map != null && targetId != null) {
          try {
            final status = map['status']?.toString() ?? '';
            final statusUpdate = ChatStatusUpdate.fromJson(map);
            applyMergedStatusUpdate(
              targetId: targetId,
              statusUpdate: statusUpdate,
              metadataStatus: status,
              storeMetadataStatus: status.isNotEmpty,
            );
          } catch (_) {}
        }
      } else if (type == 'event:tool' && payload != null) {
        if (!matchesCurrentStreamSession(incomingSessionId)) {
          return;
        }
        // Accept files from both 'result' and 'files'
        final files = [
          ..._extractFilesFromResult(payload['files']),
          ..._extractFilesFromResult(payload['result']),
        ];
        if (files.isNotEmpty) {
          final msgs = getMessages();
          if (msgs.isNotEmpty && msgs.last.role == 'assistant') {
            final existing = msgs.last.files ?? <Map<String, dynamic>>[];
            final merged = [...existing, ...files];
            updateLastMessageWith((m) => m.copyWith(files: merged));
          }
        }
      } else if (type == 'event:message:delta' && payload != null) {
        if (resolveTargetMessageIdForStream(
              messageId,
              eventType: 'event:message:delta',
              incomingSessionId: incomingSessionId,
              allowBindingForeignMessage: true,
            ) !=
            null) {
          final content = payload['content']?.toString() ?? '';
          if (content.isNotEmpty) {
            appendVisibleAssistantText(content);
          }
        }
      } else {
        // Log unknown event types to catch any follow-up events we might be missing
        if (type != null && type.toString().contains('follow')) {
          DebugLogger.log(
            'Unknown follow-up related event: $type',
            scope: 'streaming/helper',
          );
        }
      }
    } catch (_) {}
  }

  void channelEventsHandler(
    Map<String, dynamic> ev,
    void Function(dynamic response)? ack,
  ) {
    try {
      if (localResourcesDisposed) {
        return;
      }
      final data = ev['data'];
      if (data == null) return;
      if (socketEventIsForThisReply(ev)) missedDoneRecovery.noteActivity();
      final type = data['type'];
      final payload = data['data'];
      if (isObsoleteStream) {
        return;
      }
      if (streamHasBeenSuperseded()) {
        retireObsoleteStream(
          'Superseded by channel event ${type ?? 'unknown'}',
          incomingMessageId: null,
        );
        return;
      }
      if (type == 'message' && payload is Map) {
        final content = payload['content']?.toString() ?? '';
        if (content.isNotEmpty) {
          appendVisibleAssistantText(content);
        }
      } else {
        // Log channel events that might include follow-ups
        if (type != null && type.toString().contains('follow')) {
          DebugLogger.log(
            'Channel follow-up event: $type',
            scope: 'streaming/helper',
          );
        }
      }
    } catch (_) {}
  }

  // Register socket handlers directly. Events buffered before registration
  // are replayed synchronously via addChatEventHandler's built-in replay.
  if (socketService != null && !localResourcesDisposed) {
    // The replay is checked against the stream's session, so take the
    // socket's current one first: frames it buffered since it reconnected
    // carry that one.
    if (session.transport == ChatCompletionTransport.taskSocket) {
      reconcileStreamSession();
    }
    final chatSub = socketService.addChatEventHandler(
      conversationId: activeConversationId,
      sessionId: currentStreamSessionId,
      messageId: assistantMessageId,
      requireFocus: false,
      keepsAliveInBackground: true,
      onReplayGap: (reason) {
        DebugLogger.log(
          'socket replay gap; requesting authoritative snapshot',
          scope: 'streaming/helper',
          data: {'reason': reason.name},
        );
        unawaited(refreshConversationSnapshot(recoverAuthoritativeState: true));
      },
      handler: chatHandler,
    );
    if (localResourcesDisposed) {
      chatSub.dispose();
    } else {
      addSocketSubscription(chatSub.dispose);

      final channelSub = socketService.addChannelEventHandler(
        conversationId: activeConversationId,
        sessionId: currentStreamSessionId,
        requireFocus: false,
        handler: channelEventsHandler,
      );
      if (localResourcesDisposed) {
        channelSub.dispose();
      } else {
        addSocketSubscription(channelSub.dispose);
        // After the handlers exist, so moving to the socket's session now
        // moves them too.
        if (session.transport == ChatCompletionTransport.taskSocket) {
          missedDoneRecovery.listenToTransport();
        }
      }
    }
  }

  // -----------------------------------------------------------------------
  // Transport dispatch
  // -----------------------------------------------------------------------

  switch (session.transport) {
    case ChatCompletionTransport.httpStream:
      if (localResourcesDisposed) break;
      // Parse the SSE byte stream directly via the typed parser.
      bool receivedDone = false;
      final sub = parseOpenWebUIStream(session.byteStream!).listen(
        (update) {
          if (localResourcesDisposed) {
            return;
          }
          try {
            applyParsedOpenWebUIUpdate(
              update,
              onDone: () {
                receivedDone = true;
                handleCompletionDone(
                  allowEmptyContentRecovery: true,
                  refreshSnapshotAfterCompleted: true,
                );
              },
              onStructuredDoneEvent: () {
                receivedDone = true;
              },
              handleEvent: (type, data) {
                if (handleHttpStreamEventFastPath(type: type, data: data)) {
                  return true;
                }
                chatHandler({
                  'message_id': assistantMessageId,
                  'data': {'type': type, 'data': data},
                }, null);
                return true;
              },
            );
          } catch (e) {
            DebugLogger.error(
              'httpStream update handler error',
              scope: 'streaming/helper',
              error: e,
            );
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (localResourcesDisposed) {
            return;
          }
          if (error is HeldReplyUnresolved) {
            // The server may still be writing this reply: say so, rather than
            // closing the turn as an empty answer. Nothing is sent again.
            applyAssistantServerPatch(
              targetId: assistantMessageId,
              buildPatch: (_) => const _AssistantServerPatch(
                error: ChatMessageError(content: kHeldReplyUnresolvedMessage),
              ),
            );
            wrappedFinishStreaming();
            return;
          }
          DebugLogger.error(
            'httpStream parse error',
            scope: 'streaming/helper',
            error: error,
          );
          wrappedFinishStreaming();
        },
        onDone: () {
          // Stream ended. If we already received [DONE], nothing to do.
          if (localResourcesDisposed || receivedDone || hasFinished) return;

          DebugLogger.log(
            'httpStream ended without [DONE] - attempting recovery',
            scope: 'streaming/helper',
          );

          // Try to recover from server state.
          unawaited(
            (() async {
              try {
                final result = await pollServerForMessage();
                if (hasFinished) return;

                if (result != null) {
                  final applied = applyServerContent(
                    result.content,
                    result.followUps,
                    finishIfDone: true,
                    isDone: result.isDone,
                    source: 'httpStream premature-end recovery',
                    output: result.output,
                    errorContent: result.errorContent,
                    errorRelay: result.errorRelay,
                    errorRevisionAtRead: result.errorRevision,
                  );
                  if (applied) {
                    syncImages();
                    if (hasFinished) {
                      return;
                    }
                  }
                }
              } catch (e) {
                DebugLogger.log(
                  'httpStream recovery poll failed: $e',
                  scope: 'streaming/helper',
                );
              }
              // If recovery didn't finish streaming, finish now.
              wrappedFinishStreaming();
            })(),
          );
        },
      );
      addSocketSubscription(() {
        sub.cancel();
      });

    case ChatCompletionTransport.taskSocket:
      if (localResourcesDisposed) break;
      // For task/socket streaming the HTTP response body is typically empty
      // or very short (just the task_id JSON). We set up a
      // StreamController + StreamingResponseController so the existing
      // onComplete / onChunk / onError wiring is preserved.
      final pc = StreamController<String>.broadcast();
      taskSocketIngressController = pc;

      // If there's a byteStream from the HTTP response, forward it.
      if (session.byteStream != null) {
        httpSubscription = session.byteStream!
            .transform(utf8.decoder)
            .listen(
              (data) {
                if (!localResourcesDisposed && !pc.isClosed) {
                  pc.add(data);
                }
              },
              onDone: () {
                DebugLogger.stream(
                  'taskSocket HTTP stream completed '
                  '- WebSocket handles content delivery',
                );
                if (!pc.isClosed) {
                  pc.close();
                }
              },
              onError: (Object error, StackTrace stackTrace) {
                if (!localResourcesDisposed && !pc.isClosed) {
                  pc.addError(error, stackTrace);
                }
              },
            );
      } else {
        // No byte stream to forward — close the controller immediately so
        // the StreamingResponseController treats the HTTP side as complete.
        Future.microtask(() {
          if (!pc.isClosed) pc.close();
        });
      }

      streamController = StreamingResponseController(
        stream: pc.stream,
        onChunk: (chunk) {
          if (localResourcesDisposed) {
            return;
          }
          var effectiveChunk = chunk;
          if (webSearchEnabled && !isSearching) {
            if (chunk.contains('[SEARCHING]') ||
                chunk.contains('Searching the web') ||
                chunk.contains('web search')) {
              isSearching = true;
              updateLastMessageWith(
                (message) => message.copyWith(
                  content: '🔍 Searching the web...',
                  metadata: {'webSearchActive': true},
                ),
              );
              return;
            }
          }

          if (isSearching &&
              (chunk.contains('[/SEARCHING]') ||
                  chunk.contains('Search complete'))) {
            isSearching = false;
            updateLastMessageWith(
              (message) =>
                  message.copyWith(metadata: {'webSearchActive': false}),
            );
            effectiveChunk = effectiveChunk
                .replaceAll('[SEARCHING]', '')
                .replaceAll('[/SEARCHING]', '');
          }

          // Whitespace-only chunks are real content: dropping a " " or
          // "\n\n" delta glues words together and loses paragraph breaks.
          if (effectiveChunk.isNotEmpty) {
            appendVisibleAssistantText(effectiveChunk);
          }
        },
        onComplete: () {
          if (localResourcesDisposed) {
            return;
          }
          DebugLogger.log(
            'taskSocket HTTP stream complete '
            '(socketSubs=${socketSubscriptions.length}, '
            'socketConnected=${socketService?.isConnected})',
            scope: 'streaming/helper',
          );

          if (socketSubscriptions.isEmpty) {
            DebugLogger.log(
              'No socket subscriptions - finishing streaming on HTTP complete',
              scope: 'streaming/helper',
            );
            wrappedFinishStreaming();
            Future.microtask(refreshConversationSnapshot);
          } else {
            DebugLogger.log(
              'Socket subscriptions active '
              '- waiting for socket done signal',
              scope: 'streaming/helper',
            );
            startMissedDoneRecovery();
          }
        },
        onError: (error, stackTrace) async {
          if (localResourcesDisposed) {
            return;
          }
          DebugLogger.error(
            'taskSocket stream error',
            scope: 'streaming/helper',
            error: error,
            data: {
              'conversationId': activeConversationId,
              'messageId': assistantMessageId,
              'modelId': modelId,
            },
          );

          final errorText = error.toString();
          final isRecoverable =
              error is! FormatException &&
              (errorText.contains('SocketException') ||
                  errorText.contains('TimeoutException') ||
                  errorText.contains('HandshakeException'));

          if (isRecoverable && socketService != null) {
            try {
              final connected = await socketService.ensureConnected(
                timeout: const Duration(seconds: 5),
              );
              if (connected) {
                DebugLogger.log(
                  'Socket recovery successful',
                  scope: 'streaming/helper',
                );
                return;
              }
            } catch (e) {
              DebugLogger.log(
                'Socket recovery failed: $e',
                scope: 'streaming/helper',
              );
            }
          }

          disposeSocketSubscriptions();
          wrappedFinishStreaming();
          Future.microtask(refreshConversationSnapshot);
        },
      );

    case ChatCompletionTransport.jsonCompletion:
      if (localResourcesDisposed) break;
      // Non-streamed: apply the JSON payload immediately.
      Future.microtask(() {
        if (localResourcesDisposed) {
          return;
        }
        try {
          final payload = session.jsonPayload ?? const <String, dynamic>{};

          // Apply error if present
          if (payload['error'] != null) {
            final error = payload['error'];
            final errorMap = error is Map<String, dynamic>
                ? error
                : <String, dynamic>{'message': error.toString()};
            applyAssistantServerPatch(
              targetId: assistantMessageId,
              buildPatch: (_) => _AssistantServerPatch(
                error: answerError(
                  errorMap['message']?.toString(),
                  raw: errorMap,
                ),
              ),
            );
            wrappedFinishStreaming();
            return;
          }

          // Extract content from choices
          final choices = payload['choices'];
          if (choices is List && choices.isNotEmpty) {
            final firstChoice = choices.first;
            if (firstChoice is Map<String, dynamic>) {
              final message = firstChoice['message'];
              if (message is Map<String, dynamic>) {
                final content = message['content']?.toString() ?? '';
                if (content.isNotEmpty) {
                  replaceVisibleAssistantSnapshot(content);
                }
              }
            }
          }

          final usage = payload['usage'];
          final usagePatch = usage is Map && usage.isNotEmpty
              ? Map<String, dynamic>.from(usage)
              : null;
          final normalizedOutputItems = _normalizeJsonMapList(
            payload['output'],
          );
          final hasOutputSnapshot = payload['output'] is List;
          if (hasOutputSnapshot) {
            latestResponseOutputItems = normalizedOutputItems;
            final outputBlocks = parseOpenWebUIStructuredOutput(
              normalizedOutputItems,
            );
            replaceVisibleAssistantStructuredOutput(outputBlocks);
          }
          final selectedModelId = payload['selected_model_id']?.toString();
          final metadataPatch =
              selectedModelId != null && selectedModelId.isNotEmpty
              ? <String, dynamic>{
                  'selectedModelId': selectedModelId,
                  'arena': true,
                }
              : null;
          final rawSources = payload['sources'] ?? payload['citations'];
          final normalizedSources = _normalizeSourcesPayload(rawSources);
          final parsedSources =
              normalizedSources == null || normalizedSources.isEmpty
              ? const <ChatSourceReference>[]
              : parseOpenWebUISourceList(normalizedSources);
          if (usagePatch != null ||
              hasOutputSnapshot ||
              metadataPatch != null ||
              parsedSources.isNotEmpty) {
            applyAssistantServerPatch(
              targetId: assistantMessageId,
              buildPatch: (current) => _AssistantServerPatch(
                usage: usagePatch,
                output: hasOutputSnapshot ? normalizedOutputItems : null,
                metadata: metadataPatch,
                mergeMetadata: metadataPatch != null,
                sources: parsedSources.isEmpty
                    ? null
                    : _mergeSourceReferences(
                        existing: current.sources,
                        incoming: parsedSources,
                      ),
              ),
            );
          }

          wrappedFinishStreaming();
        } catch (e) {
          DebugLogger.error(
            'jsonCompletion processing error',
            scope: 'streaming/helper',
            error: e,
          );
          wrappedFinishStreaming();
        }
      });
  }

  return ActiveChatStream(
    controller: streamController,
    socketSubscriptions: socketSubscriptions,
    isDisposed: () => localResourcesDisposed,
    disposeWatchdog: () => disposeLocalStreamingResources(
      // During normal completion the notifier synchronously releases the
      // transport handle, but the intended post-completion sync may continue.
      // Every later/external invocation is an ownership teardown, even though
      // `hasFinished` is already true.
      abandonStream: !normalCompletionReleaseInProgress,
    ),
  );
}

/// Normalizes incoming file payloads and merges them with existing files
/// on the assistant message, deduplicating by URL. A file already there
/// takes the id and name a later entry for the same URL brings.
///
/// Returns the merged list if anything was added, or `null` if no update is
/// needed (all files were duplicates with nothing new, or empty).
List<Map<String, dynamic>>? _mergeNormalizedFiles({
  required List<Map<String, dynamic>> incoming,
  required List<Map<String, dynamic>> existing,
}) {
  if (incoming.isEmpty) return null;

  final merged = <Map<String, dynamic>>[...existing];
  var changed = false;
  for (final f in incoming) {
    final url = f['url'] as String?;
    if (url == null || url.isEmpty) continue;
    final entry = _fileEntryFromUrl(url, sourceEntry: f);
    final index = merged.indexWhere((file) => file['url'] == url);
    if (index < 0) {
      merged.add(entry);
      changed = true;
      continue;
    }
    final kept = merged[index];
    final added = <String, dynamic>{
      for (final key in const ['id', 'name', 'filename'])
        if ((kept[key]?.toString() ?? '').isEmpty &&
            (entry[key]?.toString() ?? '').isNotEmpty)
          key: entry[key],
    };
    if (added.isNotEmpty) {
      merged[index] = {...kept, ...added};
      changed = true;
    }
  }

  return changed ? merged : null;
}

/// Builds a normalized file entry from a URL, preserving any server-declared
/// type/content_type so videos (mp4 et al.) are not mislabeled as images.
Map<String, dynamic> _fileEntryFromUrl(
  String url, {
  Map<dynamic, dynamic>? sourceEntry,
}) {
  final contentType =
      (sourceEntry?['content_type'] ??
              sourceEntry?['contentType'] ??
              sourceEntry?['mime_type'] ??
              sourceEntry?['mimeType'])
          ?.toString()
          .toLowerCase()
          .trim() ??
      '';
  final declaredType = sourceEntry?['type']?.toString().toLowerCase() ?? '';
  final declaredName =
      sourceEntry?['filename']?.toString() ??
      sourceEntry?['name']?.toString() ??
      '';
  String type;
  if (contentType.startsWith('video/')) {
    type = 'video';
  } else if (contentType.startsWith('image/')) {
    type = 'image';
  } else if (declaredType == 'video') {
    type = 'video';
  } else if (declaredType == 'image') {
    type = 'image';
  } else {
    final inferredFromName = declaredName.isEmpty
        ? 'file'
        : inferFileTypeFromUrl(declaredName);
    type = inferredFromName == 'video' || inferFileTypeFromUrl(url) == 'video'
        ? 'video'
        : 'image';
  }
  final entry = <String, dynamic>{'type': type, 'url': url};
  if (contentType.isNotEmpty) {
    entry['content_type'] = contentType;
  }
  // The reply is saved back to the server with its files, so a file the
  // server saved on the message (a generated video, say) keeps its id and
  // name, as the server and the web client read them.
  for (final key in const ['id', 'name']) {
    final value = sourceEntry?[key]?.toString() ?? '';
    if (value.isNotEmpty) {
      entry[key] = value;
    }
  }
  // Keep the declared name so players/exporters pick the right container
  // even when the delivery URL has no extension (e.g. Files API URLs).
  if (declaredName.isNotEmpty) {
    entry['filename'] = declaredName;
  }
  return entry;
}

List<Map<String, dynamic>> _extractFilesFromResult(dynamic resp) {
  final results = <Map<String, dynamic>>[];
  if (resp == null) return results;
  dynamic r = resp;
  if (r is String) {
    try {
      r = jsonDecode(r);
    } catch (_) {}
  }
  if (r is List) {
    for (final item in r) {
      if (item is String && item.isNotEmpty) {
        results.add(_fileEntryFromUrl(item));
      } else if (item is Map) {
        final url = item['url'];
        final b64 = item['b64_json'] ?? item['b64'];
        if (url is String && url.isNotEmpty) {
          results.add(_fileEntryFromUrl(url, sourceEntry: item));
        } else if (b64 is String && b64.isNotEmpty) {
          results.add({'type': 'image', 'url': 'data:image/png;base64,$b64'});
        }
      }
    }
    return results;
  }
  if (r is! Map) return results;
  final data = r['data'];
  if (data is List) {
    for (final item in data) {
      if (item is Map) {
        final url = item['url'];
        final b64 = item['b64_json'] ?? item['b64'];
        if (url is String && url.isNotEmpty) {
          results.add(_fileEntryFromUrl(url, sourceEntry: item));
        } else if (b64 is String && b64.isNotEmpty) {
          results.add({'type': 'image', 'url': 'data:image/png;base64,$b64'});
        }
      } else if (item is String && item.isNotEmpty) {
        results.add(_fileEntryFromUrl(item));
      }
    }
  }
  final images = r['images'];
  if (images is List) {
    for (final item in images) {
      if (item is String && item.isNotEmpty) {
        results.add(_fileEntryFromUrl(item));
      } else if (item is Map) {
        final url = item['url'];
        final b64 = item['b64_json'] ?? item['b64'];
        if (url is String && url.isNotEmpty) {
          results.add(_fileEntryFromUrl(url, sourceEntry: item));
        } else if (b64 is String && b64.isNotEmpty) {
          results.add({'type': 'image', 'url': 'data:image/png;base64,$b64'});
        }
      }
    }
  }
  final files = r['files'];
  if (files is List) {
    results.addAll(_extractFilesFromResult(files));
  }
  final singleUrl = r['url'];
  if (singleUrl is String && singleUrl.isNotEmpty) {
    results.add(_fileEntryFromUrl(singleUrl, sourceEntry: r));
  }
  final singleB64 = r['b64_json'] ?? r['b64'];
  if (singleB64 is String && singleB64.isNotEmpty) {
    results.add({'type': 'image', 'url': 'data:image/png;base64,$singleB64'});
  }
  return results;
}

Map<String, dynamic>? _asStringMap(dynamic value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, val) => MapEntry(key.toString(), val));
  }
  return null;
}

List<dynamic>? _normalizeSourcesPayload(dynamic raw) {
  if (raw == null) {
    return null;
  }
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

List<String> _parseFollowUpsField(dynamic raw) {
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

/// Maps Open WebUI's notification `type` string onto the port's levels.
UiNoticeLevel _noticeLevel(String type) => switch (type) {
  'success' => UiNoticeLevel.success,
  'error' => UiNoticeLevel.error,
  'warning' || 'warn' => UiNoticeLevel.warning,
  _ => UiNoticeLevel.info,
};

/// What a stream's missed-`done` recovery is waiting for.
enum _RecoveryPolicy {
  /// The socket went quiet: poll after [_quietRecoveryDelay], doubling up to
  /// [_quietRecoveryMaxDelay]. Only the server's own `done` finishes the
  /// reply.
  quiet,

  /// The server said the reply is over: poll every [_endedRecoveryDelay].
  /// Stable snapshots may finish the reply from what it shows. A reply never
  /// goes back to [quiet].
  ended,
}

/// What one recovery poll is for, which decides what its snapshot may do.
enum _RecoveryPoll {
  /// Under [_RecoveryPolicy.quiet], or a reconnect's catch-up then: only the
  /// server's own `done` finishes the reply.
  quiet,

  /// Under [_RecoveryPolicy.ended]: stable snapshots may finish the reply.
  ended,

  /// The poll `chat:active` false asks for: the server's task is gone, so
  /// the reply finishes from whatever it shows.
  chatInactive,
}

enum _RecoveryPollResult { finished, stillStreaming, failed }

/// How long after a reconnect its catch-up poll waits.
const Duration _reconnectCatchUpDelay = Duration(milliseconds: 500);

/// Makes every poll that recovers a reply whose `done` the socket missed,
/// one request at a time.
///
/// Its state is the policy, the quiet wait, the failed attempts, whether it
/// is parked, the polls asked for (after `chat:active` false, or a
/// reconnect), the request out and a generation. Every signal (socket events
/// for the reply, the socket's health, reconnects and foreground or lease
/// changes, poll results) goes through [_reschedule], which recomputes the
/// one timer from that state and the socket's facts.
///
/// Each poll takes the next generation, and so does each signal that makes
/// its answer stale: a socket event for the reply, or a policy change. Only
/// a poll still current when it returns may apply its snapshot, bind the
/// reply's server message, or set the next wait. A stale poll's request is
/// still out, though, and no other starts until it returns: a poll that
/// comes due meanwhile runs then.
class _MissedDoneRecovery {
  _MissedDoneRecovery({
    required SocketService? socketService,
    required bool Function() mayRecover,
    required void Function() reconcileSession,
    required Future<_RecoveryPollResult> Function(
      _RecoveryPoll poll, {
      required bool lastAttempt,
      required bool Function() isCurrent,
    })
    poll,
  }) : _socketService = socketService,
       _mayRecover = mayRecover,
       _reconcileSession = reconcileSession,
       _poll = poll;

  final SocketService? _socketService;
  final bool Function() _mayRecover;
  final void Function() _reconcileSession;
  final Future<_RecoveryPollResult> Function(
    _RecoveryPoll poll, {
    required bool lastAttempt,
    required bool Function() isCurrent,
  })
  _poll;

  /// Failed requests tried again, 1 s and then 2 s later, before the poll
  /// counts as missed.
  static const int _retriesAfterFailure = 2;

  _RecoveryPolicy _policy = _RecoveryPolicy.quiet;
  Duration _quietDelay = _quietRecoveryDelay;
  int _failedAttempts = 0;
  bool _started = false;
  bool _parked = false;
  bool _finished = false;
  bool _disposed = false;
  bool _chatInactivePollDue = false;
  bool _catchUpDue = false;
  int _generation = 0;

  /// The generation of the request out, or null when none is.
  int? _requestGeneration;

  /// A poll came due while a stale request was out, and runs when it returns.
  bool _pollDue = false;
  Completer<void>? _idle;
  Timer? _timer;
  final _transportSignals = <StreamSubscription<Object?>>[];

  bool get _requestOut => _requestGeneration != null;

  // In the background a socket that a lease keeps up can still miss done,
  // so only a socket let go there (no lease, or no network) holds polls
  // back. In the foreground they run even offline.
  bool get _transportKept {
    final service = _socketService;
    return service == null ||
        service.isAppForeground ||
        service.mayMaintainTransport;
  }

  /// Completes when no recovery request is out, so that another poll for
  /// the reply can start without overlapping one.
  Future<void> get idle {
    if (!_requestOut) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  void listenToTransport() {
    final service = _socketService;
    if (service == null || _disposed) return;
    _transportSignals
      ..add(service.healthStream.listen((_) => noteTransportChanged()))
      ..add(
        service.transportPolicyChanges.listen((_) => noteTransportChanged()),
      );
    // The socket may have connected a new session since the stream took its
    // own, with nothing left to announce it.
    _reconcileSession();
  }

  void start() {
    if (_started) return;
    _started = true;
    _reschedule();
  }

  /// A socket event for this reply: the socket is alive, so the wait starts
  /// over, and a poll still out answers from before the event.
  void noteActivity() {
    if (_disposed) return;
    _generation++;
    _quietDelay = _quietRecoveryDelay;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// A terminal `finish_reason`.
  void noteServerEnded() {
    if (_disposed || _policy == _RecoveryPolicy.ended) return;
    _policy = _RecoveryPolicy.ended;
    _generation++;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// `chat:active` false: the reply has ended, and is polled right away.
  void noteChatInactive() {
    if (_disposed || _chatInactivePollDue) return;
    _policy = _RecoveryPolicy.ended;
    _chatInactivePollDue = true;
    _generation++;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// The socket reconnected and may have missed events while it was down,
  /// so the reply is polled shortly.
  void noteReconnected() {
    if (_disposed) return;
    _reconcileSession();
    _catchUpDue = true;
    // The poll already due catches up.
    if (_pollDue) return;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  void noteTransportChanged() {
    if (_disposed) return;
    _reconcileSession();
    _reschedule();
  }

  void dispose() {
    _disposed = true;
    _stopWaiting();
    for (final subscription in _transportSignals) {
      unawaited(subscription.cancel());
    }
    _transportSignals.clear();
  }

  void _reschedule({bool restartWait = false}) {
    if (_disposed || !_started || _finished) return;
    if (!_mayRecover()) {
      _stopWaiting();
      return;
    }
    if (!_transportKept) {
      _stopWaiting();
      _parked = true;
      return;
    }
    if (_parked) {
      _parked = false;
      _reconcileSession();
      _quietDelay = _quietRecoveryDelay;
      _failedAttempts = 0;
      restartWait = true;
    }
    // A current poll's own result reschedules.
    if (_requestGeneration == _generation) return;
    if ((_timer != null || _pollDue) && !restartWait) return;
    _stopWaiting();
    _timer = Timer(_nextDelay, _fire);
  }

  Duration get _nextDelay {
    if (_failedAttempts > 0) return Duration(seconds: _failedAttempts);
    if (_chatInactivePollDue) return Duration.zero;
    if (_catchUpDue) return _reconnectCatchUpDelay;
    return _policy == _RecoveryPolicy.ended ? _endedRecoveryDelay : _quietDelay;
  }

  void _stopWaiting() {
    _timer?.cancel();
    _timer = null;
    _pollDue = false;
  }

  void _fire() {
    _timer = null;
    if (_disposed || _finished || !_mayRecover()) return;
    if (!_transportKept) {
      _reschedule();
      return;
    }
    if (_requestOut) {
      _pollDue = true;
      return;
    }
    final generation = ++_generation;
    _requestGeneration = generation;
    _catchUpDue = false;
    final poll = _chatInactivePollDue
        ? _RecoveryPoll.chatInactive
        : _policy == _RecoveryPolicy.ended
        ? _RecoveryPoll.ended
        : _RecoveryPoll.quiet;
    if (poll == _RecoveryPoll.quiet && _failedAttempts == 0) {
      final doubled = _quietDelay * 2;
      _quietDelay = doubled > _quietRecoveryMaxDelay
          ? _quietRecoveryMaxDelay
          : doubled;
    }
    unawaited(
      _runPoll(
        generation,
        poll,
        lastAttempt: _failedAttempts >= _retriesAfterFailure,
      ),
    );
  }

  Future<void> _runPoll(
    int generation,
    _RecoveryPoll poll, {
    required bool lastAttempt,
  }) async {
    bool isCurrent() => !_disposed && generation == _generation;
    _RecoveryPollResult result;
    try {
      result = await _poll(
        poll,
        lastAttempt: lastAttempt,
        isCurrent: isCurrent,
      );
    } catch (e) {
      DebugLogger.log(
        'missed-done recovery poll threw: $e',
        scope: 'streaming/helper',
      );
      result = _RecoveryPollResult.stillStreaming;
    }
    _requestGeneration = null;
    final due = _pollDue;
    _pollDue = false;
    if (!isCurrent()) {
      // What made this poll stale scheduled the next one, which may have
      // come due while it was out.
      if (due) _fire();
    } else {
      switch (result) {
        case _RecoveryPollResult.finished:
          _finished = true;
          _stopWaiting();
        case _RecoveryPollResult.failed:
          _failedAttempts++;
        case _RecoveryPollResult.stillStreaming:
          _failedAttempts = 0;
          if (poll == _RecoveryPoll.chatInactive) {
            _chatInactivePollDue = false;
          }
      }
      _reschedule(restartWait: true);
    }
    if (!_requestOut) {
      final idle = _idle;
      _idle = null;
      idle?.complete();
    }
  }
}
