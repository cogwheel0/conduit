// The parity tests' harness for one chat stream: a stream attached with
// its callbacks logged, and a socket whose chat events a test injects.
import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/streaming_helper.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:dio/dio.dart';

/// Minimal [ApiService] for testing.
ApiService buildFakeApi({Map<String, dynamic>? pollResponse}) {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'http://localhost:0',
    ),
    workerManager: WorkerManager(),
  );
  api.dio.httpClientAdapter = StubAdapter(pollResponse: pollResponse);
  api.dio.interceptors.clear();
  return api;
}
/// Adapter that optionally returns a canned poll response.
class StubAdapter implements HttpClientAdapter {
  StubAdapter({this.pollResponse});

  final Map<String, dynamic>? pollResponse;
  final cancelledIds = <String>[];
  final stoppedTaskIds = <String>[];
  final stoppedChatIds = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    // Track task stop calls (path may include full URL or relative path)
    if (options.method == 'POST' && options.path.contains('/api/tasks/stop/')) {
      final taskId = options.path.split('/').last;
      stoppedTaskIds.add(taskId);
      return ResponseBody(
        Stream.value(utf8.encode('{"status": true}')),
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }

    if (options.method == 'POST' &&
        options.path.contains('/api/tasks/chat/') &&
        options.path.endsWith('/stop')) {
      const prefix = '/api/tasks/chat/';
      const suffix = '/stop';
      final start = options.path.indexOf(prefix) + prefix.length;
      final end = options.path.length - suffix.length;
      stoppedChatIds.add(
        Uri.decodeComponent(options.path.substring(start, end)),
      );
      return ResponseBody(
        Stream.value(utf8.encode('{"status": true}')),
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }

    if (pollResponse != null && options.method == 'GET') {
      return ResponseBody(
        Stream.value(utf8.encode(jsonEncode(pollResponse))),
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }

    return ResponseBody(
      Stream.value(utf8.encode('{}')),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Answers Open WebUI 0.13's temporary chat resume with [status] and [body],
/// Encodes a single SSE frame.
List<int> sseFrame(Map<String, dynamic> json) {
  return utf8.encode('data: ${jsonEncode(json)}\n\n');
}

/// Encodes the [DONE] sentinel.
List<int> sseDone() => utf8.encode('data: [DONE]\n\n');
// ---------------------------------------------------------------------------
// Callback collector (reused pattern from streaming_helper_transport_test)
// ---------------------------------------------------------------------------

class CallbackLog {
  final appendedChunks = <String>[];
  final replacedContents = <String>[];
  final messageUpdaters = <ChatMessage Function(ChatMessage)>[];
  int finishCount = 0;
  int flushCount = 0;

  List<ChatMessage> messages;

  CallbackLog({List<ChatMessage>? initialMessages})
    : messages = initialMessages ?? fakeStreamingMessages();

  void appendToLastMessage(String c) {
    appendedChunks.add(c);
    if (messages.isNotEmpty && messages.last.role == 'assistant') {
      final last = messages.last;
      messages = [
        ...messages.sublist(0, messages.length - 1),
        last.copyWith(content: last.content + c),
      ];
    }
  }

  void replaceLastMessageContent(String c) {
    replacedContents.add(c);
    if (messages.isNotEmpty && messages.last.role == 'assistant') {
      final last = messages.last;
      messages = [
        ...messages.sublist(0, messages.length - 1),
        last.copyWith(content: c),
      ];
    }
  }

  void bufferLastMessageContent(String c) {
    replaceLastMessageContent(c);
  }

  void updateLastMessageWith(ChatMessage Function(ChatMessage) updater) {
    messageUpdaters.add(updater);
    if (messages.isNotEmpty && messages.last.role == 'assistant') {
      final last = messages.last;
      messages = [...messages.sublist(0, messages.length - 1), updater(last)];
    }
  }

  void finishStreaming() {
    finishCount++;
    if (messages.isNotEmpty && messages.last.role == 'assistant') {
      final last = messages.last;
      messages = [
        ...messages.sublist(0, messages.length - 1),
        last.copyWith(isStreaming: false),
      ];
    }
  }

  void completeStreamingUi() {
    if (messages.isNotEmpty && messages.last.role == 'assistant') {
      final last = messages.last;
      messages = [
        ...messages.sublist(0, messages.length - 1),
        last.copyWith(isStreaming: false),
      ];
    }
  }

  List<ChatMessage> getMessages() => messages;

  void flushStreamingBuffer() {
    flushCount++;
  }

  void updateMessageById(
    String id,
    ChatMessage Function(ChatMessage current) updater,
  ) {
    final index = messages.indexWhere((message) => message.id == id);
    if (index == -1) {
      return;
    }
    final updated = updater(messages[index]);
    messages = [...messages.take(index), updated, ...messages.skip(index + 1)];
  }
}

List<ChatMessage> fakeStreamingMessages({
  String id = 'msg-1',
  String content = '',
  Map<String, dynamic>? metadata,
}) {
  return [
    ChatMessage(
      id: id,
      role: 'assistant',
      content: content,
      timestamp: DateTime.now(),
      isStreaming: true,
      metadata: metadata,
    ),
  ];
}

/// Helper: call attachUnifiedChunkedStreaming with minimal boilerplate.
ActiveChatStream attachTransport({
  required ChatCompletionSession session,
  required CallbackLog log,
  ApiService? api,
  WorkerManager? workerManager,
  String assistantMessageId = 'msg-1',
  String sessionId = 'sess-1',
  String? activeConversationId = 'conv-1',
  SocketService? socketService,
  void Function(String? chatId, bool active)? onChatActiveChanged,
  bool viaTether = false,
}) {
  return attachUnifiedChunkedStreaming(
    session: session,
    webSearchEnabled: false,
    assistantMessageId: assistantMessageId,
    modelId: 'test-model',
    modelItem: const <String, dynamic>{},
    sessionId: sessionId,
    activeConversationId: activeConversationId,
    api: api ?? buildFakeApi(),
    socketService: socketService,
    onChatActiveChanged: onChatActiveChanged,
    workerManager: workerManager ?? WorkerManager(maxConcurrentTasks: 1),
    appendToLastMessage: log.appendToLastMessage,
    bufferLastMessageContent: log.bufferLastMessageContent,
    replaceLastMessageContent: log.replaceLastMessageContent,
    updateLastMessageWith: log.updateLastMessageWith,
    appendStatusUpdate: (_, _) {},
    upsertCodeExecution: (_, _) {},
    appendSourceReference: (_, _) {},
    updateMessageById: log.updateMessageById,
    completeStreamingUi: log.completeStreamingUi,
    finishStreaming: log.finishStreaming,
    getMessages: log.getMessages,
    getVisibleStreamingContent: () => null,
    flushStreamingBuffer: log.flushStreamingBuffer,
    viaTether: viaTether,
  );
}

// ---------------------------------------------------------------------------
// Socket event injection helper
// ---------------------------------------------------------------------------

class FakeSocketInjector {
  final _registrations = <ChatHandlerRegistration>[];

  /// Fires the socket's reconnect signal; [sessionId] is the session it is
  /// connected as, at first the one the stream was sent with.
  final reconnects = StreamController<void>.broadcast();
  String sessionId = 'sess-1';

  bool get hasChatHandler => _registrations.isNotEmpty;

  /// Reports that events were dropped from the replay buffer.
  void replayGap() {
    for (final registration in List<ChatHandlerRegistration>.from(
      _registrations,
    )) {
      registration.onReplayGap?.call(SocketReplayGapReason.eventLimit);
    }
  }

  void emitChatEvent(
    String type,
    dynamic payload, {
    String? conversationId,
    String? messageId,
    String? sessionId,
  }) {
    final raw = <String, dynamic>{
      'chat_id': ?conversationId,
      'message_id': ?messageId,
      'session_id': ?sessionId,
      'data': {
        'type': type,
        'data': payload,
        'chat_id': ?conversationId,
        'message_id': ?messageId,
        'session_id': ?sessionId,
      },
    };
    for (final registration in List<ChatHandlerRegistration>.from(
      _registrations,
    )) {
      if (!shouldDeliver(
        registration.conversationId,
        registration.sessionId,
        registration.messageId,
        conversationId,
        sessionId,
        messageId,
        registration.requireFocus,
      )) {
        continue;
      }
      registration.handler(raw, null);
    }
  }
}

class ChatHandlerRegistration {
  const ChatHandlerRegistration({
    required this.id,
    required this.conversationId,
    required this.sessionId,
    required this.messageId,
    required this.requireFocus,
    required this.handler,
    this.onReplayGap,
  });

  final String id;
  final String? conversationId;
  final String? sessionId;
  final String? messageId;
  final bool requireFocus;
  final SocketChatEventHandler handler;
  final SocketReplayGapCallback? onReplayGap;
}

bool shouldDeliver(
  String? registeredConversationId,
  String? registeredSessionId,
  String? registeredMessageId,
  String? incomingConversationId,
  String? incomingSessionId,
  String? incomingMessageId,
  bool requireFocus,
) {
  final matchesConversation =
      registeredConversationId == null ||
      (incomingConversationId != null &&
          registeredConversationId == incomingConversationId);
  final matchesSession =
      registeredSessionId != null &&
      incomingSessionId != null &&
      registeredSessionId == incomingSessionId;
  final matchesMessage =
      registeredMessageId != null &&
      incomingMessageId != null &&
      registeredMessageId == incomingMessageId;

  if (!matchesConversation && !matchesSession && !matchesMessage) {
    return false;
  }

  if (!requireFocus) {
    return true;
  }

  return true;
}

class MockSocketService implements SocketService {
  MockSocketService(this._injector);

  final FakeSocketInjector _injector;
  var _nextHandlerId = 0;

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    final handlerId = 'test-${_nextHandlerId++}';
    _injector._registrations.add(
      ChatHandlerRegistration(
        id: handlerId,
        conversationId: conversationId,
        sessionId: sessionId,
        messageId: messageId,
        requireFocus: requireFocus,
        handler: handler,
        onReplayGap: onReplayGap,
      ),
    );
    return SocketEventSubscription(
      () => _injector._registrations.removeWhere(
        (registration) => registration.id == handlerId,
      ),
      handlerId: handlerId,
    );
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChatEventHandler handler,
  }) => SocketEventSubscription(() {}, handlerId: 'test-channel');

  @override
  Stream<void> get onReconnect => _injector.reconnects.stream;

  @override
  Stream<SocketHealth> get healthStream => const Stream<SocketHealth>.empty();

  @override
  Stream<void> get transportPolicyChanges => const Stream<void>.empty();

  @override
  bool get isConnected => true;

  @override
  bool get isAppForeground => true;

  @override
  bool get mayMaintainTransport => true;

  @override
  String? get sessionId => _injector.sessionId;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

