part of 'hermes_desktop_canonical_test.dart';

/// An OpenWebUI chat whose latest reply came from Hermes session
/// `local-1`.
final class _MixedChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'owui-chat-1',
    title: 'Tides',
    createdAt: DateTime.utc(2030),
    updatedAt: DateTime.utc(2030),
  );
}

final class _MixedMessages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [
    ChatMessage(
      id: 'reply-1',
      role: 'assistant',
      content: 'Working on it.',
      timestamp: DateTime.utc(2030),
      metadata: const {'hermesSessionId': 'local-1'},
    ),
  ];
}

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A refusal the stub gateway answers instead of a result.
final class _Refusal implements Exception {
  const _Refusal(this.code, this.message, [this.data]);

  final int code;
  final String message;
  final Map<String, Object?>? data;
}

/// A gateway's session authority (its Webapp listener): `gateway.ready`
/// says `session_authority: true`, sessions answer with canonical snapshots,
/// and every request is recorded with its params.
final class _Authority {
  _Authority() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(ready);
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      sent.add(frame);
      final id = frame['id'];
      final method = frame['method'];
      if (id == null || method is! String) return;
      final params = Map<String, dynamic>.from(
        (frame['params'] as Map?) ?? const {},
      );
      Object? result;
      try {
        result = (handler ?? _answer)(method, params);
      } on _Refusal catch (refusal) {
        scheduleMicrotask(
          () => incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {
                'code': refusal.code,
                'message': refusal.message,
                'data': ?refusal.data,
              },
            }),
          ),
        );
        return;
      }
      if (identical(result, silent)) return;
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
        ),
      );
    });
  }

  static const Object silent = Object();

  /// What `gateway.ready` says. An empty payload makes this a legacy
  /// dashboard socket, which resolves a Bot Chat by `session_id` only.
  Map<String, Object?> readyPayload = const {'session_authority': true};
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <Map<String, dynamic>>[];

  /// Answers a request in place of the defaults; null falls back to them.
  Object? Function(String method, Map<String, dynamic> params)? handler;

  int revision = 3;
  int generation = 2;
  List<Map<String, Object?>> prompts = const [];

  /// What a snapshot lists as pending (`PendingAdmission` rows).
  List<Map<String, Object?>> pending = const [];
  Map<String, Object?>? todoState;
  String? cwd;
  String? title;

  Map<String, Object?> snapshot(String id) => {
    'session_id': id,
    'stored_session_id': id,
    'messages': const <Object?>[],
    'message_count': 0,
    'running': false,
    'authority_epoch': 1,
    'replay_epoch': 'epoch-1',
    'last_sequence': 0,
    'subscription_id': 'sub-$id',
    'revision': revision,
    'execution_generation': generation,
    'pending': pending,
    'prompts': prompts,
    'todo_state': ?todoState,
    'info': {
      'desktop_protocol': kHermesCanonicalGatewayProtocol,
      'cwd': ?cwd,
      'title': ?title,
    },
  };

  Object? defaults(String method, Map<String, dynamic> params) =>
      _answer(method, params);

  Object? _answer(String method, Map<String, dynamic> params) {
    final session = params['session_id']?.toString() ?? 'local-1';
    switch (method) {
      case 'client.capabilities':
        return {
          'server_requests': ['approval', 'clarify', 'sudo', 'secret'],
          'declines_not_shown': true,
          'canonical_clarify_batch': true,
        };
      case 'session.create':
        return snapshot('local-1');
      case 'session.resume':
        return snapshot(params['title'] != null ? 'local-bot' : session);
      case 'prompt.submit':
        return {
          'admission_id': 'adm-1',
          'ref': {'session_id': session},
          'status': 'queued',
        };
      case 'config.get':
        return {'value': 'medium'};
      case 'session.mutate':
        revision++;
        return {
          'session_id': session,
          'operation': params['operation'],
          'revision': revision,
          'execution_generation': generation,
          if (params['operation'] == 'branch')
            'branched_session_id': 'local-branch',
        };
    }
    return const <String, Object?>{};
  }

  void ready() {
    if (incoming.isClosed) return;
    incoming.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'event',
        'params': {'type': 'gateway.ready', 'payload': readyPayload},
      }),
    );
  }

  void event(
    String type,
    Map<String, Object?> payload, {
    String session = 'local-1',
    int? seq,
    int? generation,
    String? admission,
  }) => incoming.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {
        'type': type,
        'session_id': session,
        'payload': payload,
        'replay_epoch': 'epoch-1',
        'seq': ?seq,
        'execution_generation': ?generation,
        'admission_id': ?admission,
      },
    }),
  );

  void serverRequest(String id, String method, Map<String, Object?> params) =>
      incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'method': method,
          'params': params,
        }),
      );

  List<Map<String, dynamic>> calls(String method) => [
    for (final frame in sent)
      if (frame['method'] == method)
        Map<String, dynamic>.from(frame['params'] as Map),
  ];

  Future<void> dispose() => incoming.close();
}
