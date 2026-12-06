import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatMessagesNotifier,
        chatMessagesProvider,
        dispatchHermesRunFromChatForTest,
        forgetReplacedHermesStoredContent,
        hermesDesktopRewindTarget,
        hermesRewindCandidateTexts,
        kHermesStoredUserContentKey,
        regenerateEditedHermesUserMessage,
        regenerateMessage,
        stopGenerationSettledProvider;
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart'
    show regenerateHistoricalMessageById;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart'
    show deleteChatMessageGroup, resendEditedUserMessage, undoLastHermesTurn;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_earlier_history.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_stored_prompt.dart'
    show kHermesStoredPromptMeta;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

final class _Refusal implements Exception {
  const _Refusal(this.code, this.message, [this.data]);

  final int code;
  final String message;
  final Map<String, Object?>? data;
}

/// A gateway socket: the legacy wire, or a session authority's canonical
/// wire when [authority]. Every request is recorded with its params.
final class _Gateway {
  _Gateway({this.authority = false}) {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'session_authority': authority},
            },
          }),
        ),
      );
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
        result = (handler?.call(method, params)) ?? _answer(method, params);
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
      void answer() => incoming.add(
        jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      );
      final held = holdSubmit;
      if (method == 'prompt.submit' && held != null) {
        unawaited(held.future.then((_) => answer()));
        return;
      }
      scheduleMicrotask(answer);
    });
  }

  final bool authority;
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <Map<String, dynamic>>[];

  /// When set, `prompt.submit` is answered only once it completes.
  Completer<void>? holdSubmit;

  /// Answers a request in place of the defaults; null falls back to them.
  Object? Function(String method, Map<String, dynamic> params)? handler;

  /// The stored transcript an undo shortens, as Hermes does.
  _Rest? rest;

  Object? _answer(String method, Map<String, dynamic> params) {
    switch (method) {
      case 'session.resume':
        final stored = params['session_id'] ?? 'stored-1';
        return {
          'session_id': stored == 'stored-1' ? 'rt-1' : 'rt-$stored',
          'stored_session_id': stored,
          'running': false,
          if (authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
      case 'prompt.submit':
        return authority ? {'admission_id': 'adm-1'} : {'status': 'streaming'};
      case 'session.mutate':
        return {
          'revision': 6,
          'rewound_count': 2,
          if (params['operation'] == 'branch')
            'branched_session_id': 'stored-2',
        };
      case 'session.branch':
        return {
          'session_id': 'rt-2',
          'stored_session_id': 'stored-2',
          'title': 'Synthetic picnic (branch)',
        };
      case 'session.undo':
        final stored = rest;
        final last =
            stored?.transcript.lastIndexWhere((row) => row['role'] == 'user') ??
            -1;
        if (stored == null || last < 0) return {'removed': 2};
        final removed = stored.transcript.length - last;
        stored.transcript = stored.transcript.take(last).toList();
        return {'removed': removed};
      case 'config.get':
        return {'value': 'medium'};
    }
    return const <String, Object?>{};
  }

  /// Ends the turn on [session] as Hermes does, with the rows it stored
  /// for it when [receipt] is given (`persisted_turn`).
  void finishTurn({Map<String, Object?>? receipt}) {
    for (final (type, payload) in [
      ('message.start', <String, Object?>{}),
      (
        'message.complete',
        {'text': 'Synthetic reply.', 'persisted_turn': ?receipt},
      ),
      ('session.info', {'running': false}),
    ]) {
      incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': type,
            'session_id': 'rt-1',
            'payload': payload,
            if (authority) 'admission_id': 'adm-1',
          },
        }),
      );
    }
  }

  List<Map<String, dynamic>> calls(String method) => [
    for (final frame in sent)
      if (frame['method'] == method)
        Map<String, dynamic>.from(frame['params'] as Map),
  ];

  List<String> get methods => [
    for (final frame in sent)
      if (frame['id'] != null) frame['method'] as String,
  ];
}

/// Serves `/api/status` and the stored session's transcript ([others] for
/// other sessions).
final class _Rest implements HttpClientAdapter {
  _Rest(this.transcript);

  List<Map<String, Object?>> transcript;
  final others = <String, List<Map<String, Object?>>>{};

  /// When set, the next transcript read waits for it.
  Completer<void>? hold;

  /// Called with each request's path before it is answered.
  void Function(String path)? onRequest;

  /// Each request as `METHOD /path`, in order.
  final requests = <String>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    onRequest?.call(path);
    final other = RegExp(r'^/api/sessions/([^/]+)/messages$').firstMatch(path);
    final Object body;
    if (path == '/api/status') {
      body = {'auth_required': false, 'gateway_running': true};
    } else if (path == '/api/sessions/stored-1/messages') {
      final held = hold;
      hold = null;
      await held?.future;
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {'messages': transcript.skip(offset).toList()};
    } else if (other != null && others.containsKey(other.group(1))) {
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {'messages': others[other.group(1)]!.skip(offset).toList()};
    } else {
      body = <String, Object?>{};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

HermesDesktopApiService _service(
  _Gateway gateway,
  _Rest rest, {
  HermesModelSwitchPrompt? confirmModelSwitch,
}) {
  final service = HermesDesktopApiService(
    confirmModelSwitch: confirmModelSwitch,
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(
        legacyToken: 'session-token',
      ),
    ),
    dio: Dio()..httpClientAdapter = rest,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.channel,
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );
  gateway.rest = rest;
  addTearDown(() async {
    service.close();
    await gateway.incoming.close();
  });
  return service;
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

ChatMessage _message(String id, String role, String content) => ChatMessage(
  id: id,
  role: role,
  content: content,
  timestamp: DateTime(2026, 11, 7),
);

const List<Map<String, Object?>> _transcript = [
  {'id': 11, 'role': 'user', 'content': 'Plan a synthetic picnic'},
  {
    'id': 12,
    'role': 'assistant',
    'content': '',
    'tool_calls': [
      {
        'id': 'call-1',
        'function': {'name': 'web_search', 'arguments': '{}'},
      },
    ],
  },
  {'id': 13, 'role': 'tool', 'tool_call_id': 'call-1', 'content': 'ok'},
  {'id': 14, 'role': 'assistant', 'content': 'Bring sandwiches.'},
  {'id': 15, 'role': 'user', 'content': 'And drinks?'},
  {'id': 16, 'role': 'assistant', 'content': 'Lemonade.'},
];

/// The chat as Conduit shows [_transcript]: one assistant message per turn.
final _chat = [
  _message('u1', 'user', 'Plan a synthetic picnic'),
  _message('a1', 'assistant', 'Bring sandwiches.'),
  _message('u2', 'user', 'And drinks?'),
  _message('a2', 'assistant', 'Lemonade.'),
];

/// [_chat] where the user first asked "And drinks?" while Hermes held a model
/// switch, kept the chat's model, and then sent the words again: the kept
/// prompt and its note never reached the session.
final _keptChat = [
  ..._chat.take(2),
  _message('k1', 'user', 'And drinks?'),
  _message('k2', 'assistant', '').copyWith(
    metadata: const {kHermesModelSwitchKeptKey: true},
  ),
  ..._chat.skip(2),
];

class _SeededConversation extends ActiveConversationNotifier {
  _SeededConversation(this.initial);

  final Conversation initial;

  @override
  Conversation? build() => initial;
}

class _SeededMessages extends ChatMessagesNotifier {
  _SeededMessages(this.initial);

  final List<ChatMessage> initial;

  @override
  List<ChatMessage> build() => initial;

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }
}

/// [_SeededMessages] whose [setMessages] is the app's own, which brings
/// back the replies of runs this chat still holds.
class _SeededRunMessages extends ChatMessagesNotifier {
  _SeededRunMessages(this.initial);

  final List<ChatMessage> initial;

  @override
  List<ChatMessage> build() => initial;
}

/// An API server holding [_transcript] that records the sessions it makes.
class _RestTranscript extends HermesApiService {
  _RestTranscript([this.rows = _transcript])
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
        ),
      );

  final created = <String?>[];
  final deleted = <String>[];
  int forks = 0;

  /// Runs once the new session is made, before it is answered.
  void Function()? onCreated;

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    deleted.add(id);
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async => [for (final row in rows) Map<String, dynamic>.from(row)];

  final List<Map<String, Object?>> rows;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async {
    created.add(title);
    onCreated?.call();
    return 'api_copy';
  }

  @override
  Future<String> forkSession(String id) async {
    forks++;
    return 'api_fork';
  }

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => const [];
}

final _picnic = markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_stored-1',
    title: 'Synthetic picnic',
    createdAt: DateTime(2026, 11, 7),
    updatedAt: DateTime(2026, 11, 7),
    metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-1'},
  ),
);

/// Switches the connection a container's providers read.
final class _Connection extends Notifier<HermesBackendService?> {
  _Connection(this.initial);

  final HermesBackendService initial;

  @override
  HermesBackendService? build() => initial;

  void use(HermesBackendService service) => state = service;
}

ProviderContainer _chatContainer(
  HermesBackendService service,
  List<ChatMessage> messages, {
  NotifierProvider<_Connection, HermesBackendService?>? connection,
  HermesCopiedHistoryStore? copiedHistory,
}) {
  final container = ProviderContainer(
    overrides: [
      if (copiedHistory != null)
        hermesCopiedHistoryStoreProvider.overrideWithValue(copiedHistory),
      if (connection == null)
        hermesApiServiceProvider.overrideWithValue(service)
      else
        hermesApiServiceProvider.overrideWith(
          (ref) => ref.watch(connection),
        ),
      activeConversationProvider.overrideWith(
        () => _SeededConversation(_picnic),
      ),
      chatMessagesProvider.overrideWith(() => _SeededMessages(messages)),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

final _pricierModel = hermesDesktopModel(
  modelId: 'pricier-model',
  name: 'Pricier',
  provider: 'synthetic-provider',
);

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'session-token'),
  );
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_pricierModel];
}

final class _SelectedPricier extends SelectedModel {
  @override
  Model build() => _pricierModel;
}

/// [_chatContainer] that can also send turns: a regenerate, or a
/// regenerate of an earlier reply.
Future<ProviderContainer> _turnContainer(
  HermesDesktopApiService service,
  List<ChatMessage> messages, {
  bool inputImages = false,
  bool runMessages = false,
}) async {
  final container = ProviderContainer(
    overrides: [
      if (inputImages)
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
      openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
      appDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      hermesConfigProvider.overrideWith(_DesktopConfig.new),
      hermesApiServiceProvider.overrideWithValue(service),
      modelsProvider.overrideWith(_Models.new),
      selectedModelProvider.overrideWith(_SelectedPricier.new),
      activeConversationProvider.overrideWith(
        () => _SeededConversation(_picnic),
      ),
      chatMessagesProvider.overrideWith(
        () => runMessages
            ? _SeededRunMessages(messages)
            : _SeededMessages(messages),
      ),
    ],
  );
  addTearDown(container.dispose);
  container.read(hermesConfigProvider);
  await container.read(modelsProvider.future);
  return container;
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  group('after an edit', () {
    List<ChatMessage> edited() => [
      ..._chat.take(2),
      _message('u2', 'user', 'Snacks?').copyWith(
        metadata: const {kHermesStoredUserContentKey: 'And drinks?'},
      ),
      _chat[3],
    ];
    Object? storedText(ProviderContainer container) => container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.id == 'u2')
        .metadata?[kHermesStoredUserContentKey];

    // Left in place, the text before the edit could later name a turn
    // another app sent with it, and an edit would cut that one instead.
    test('the text before it is dropped once the session stores the new one',
        () async {
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks?'} : row,
      ];
      final container = _chatContainer(
        _service(_Gateway(), _Rest(stored)),
        edited(),
      );

      await forgetReplacedHermesStoredContent(container, messageId: 'u2');

      check(storedText(container)).isNull();
    });

    test('the text before it stays while the session still stores it',
        () async {
      final container = _chatContainer(
        _service(_Gateway(), _Rest(_transcript)),
        edited(),
      );

      await forgetReplacedHermesStoredContent(container, messageId: 'u2');

      check(storedText(container)).equals('And drinks?');
    });

    // The row the message was read from says which turn it is, not that
    // the session stores what the message shows now.
    test('the text before it stays for a message that knows its row', () async {
      final container = _chatContainer(_service(_Gateway(), _Rest(_transcript)), [
        for (final message in edited())
          message.id == 'u2'
              ? message.copyWith(
                  metadata: {...?message.metadata, kHermesRowIdMeta: 15},
                )
              : message,
      ]);

      await forgetReplacedHermesStoredContent(container, messageId: 'u2');

      check(storedText(container)).equals('And drinks?');
    });

    // The edit's replacement failed before its cut, and another app sent
    // the edited text as a later turn: that turn matched out of place, the
    // text before the edit was dropped, and the next regenerate cut the
    // other app's turn instead.
    test('the text before it stays when only a later turn has the new one',
        () async {
      final container = _chatContainer(
        _service(
          _Gateway(),
          _Rest([
            ..._transcript,
            {'id': 17, 'role': 'user', 'content': 'Snacks?'},
            {'id': 18, 'role': 'assistant', 'content': 'Crisps.'},
          ]),
        ),
        edited(),
      );

      await forgetReplacedHermesStoredContent(container, messageId: 'u2');

      check(storedText(container)).equals('And drinks?');
    });
  });

  group('a chat message in its transcript', () {
    final transcript = [
      for (final row in _transcript) Map<String, dynamic>.from(row),
    ];

    test('is found by its place among the user messages', () {
      final row = hermesTranscriptUserRowIndex(
        transcript: transcript,
        messages: _chat,
        index: 2,
      );
      check(row).equals(4);
      check(hermesTranscriptRowId(transcript[row!])).equals(15);
    });

    test('an edited message is found by the text it replaced', () {
      final edited = [..._chat.take(2), _message('u2', 'user', 'Snacks?')];
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: edited,
          index: 2,
        ),
      ).isNull();
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: edited,
          index: 2,
          text: 'And drinks?',
        ),
      ).equals(4);
    });

    test('a message the transcript does not hold finds nothing', () {
      final unsent = [..._chat, _message('u3', 'user', 'Never stored')];
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: unsent,
          index: 4,
        ),
      ).isNull();
    });

    test('a prompt asked again that never reached Hermes finds nothing', () {
      final once = [
        {'id': 1, 'role': 'user', 'content': 'Hi'},
        {'id': 2, 'role': 'assistant', 'content': 'Hello.'},
      ];
      final again = [
        _message('u1', 'user', 'Hi'),
        _message('a1', 'assistant', 'Hello.'),
        _message('u2', 'user', 'Hi'),
      ];
      check(
        hermesTranscriptUserRowIndex(
          transcript: once,
          messages: again,
          index: 2,
        ),
      ).isNull();
      check(
        hermesTranscriptUserRowIndex(
          transcript: once,
          messages: again,
          index: 0,
        ),
      ).equals(0);
      // Kept off a model switch, it takes no place: the same words sent
      // again are found at theirs.
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: _keptChat,
          index: 2,
        ),
      ).isNull();
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: _keptChat,
          index: 4,
        ),
      ).equals(4);
    });

    test('out of place, only the exact text matches', () {
      final stored = [
        {'id': 1, 'role': 'user', 'content': 'ok, now rewrite it'},
      ];
      check(
        hermesTranscriptUserRowIndex(
          transcript: stored,
          messages: [
            _message('x', 'user', 'Never sent'),
            _message('y', 'user', 'ok'),
          ],
          index: 1,
        ),
      ).isNull();
    });

    test('out of place, equal prompts match in order', () {
      final repeated = [
        {'id': 1, 'role': 'user', 'content': 'Again'},
        {'id': 2, 'role': 'assistant', 'content': 'One'},
        {'id': 3, 'role': 'user', 'content': 'Again'},
        {'id': 4, 'role': 'assistant', 'content': 'Two'},
      ];
      final drifted = [
        _message('x', 'user', 'Never sent'),
        _message('a', 'user', 'Again'),
        _message('b', 'assistant', 'One'),
        _message('c', 'user', 'Again'),
      ];
      // By place, the first would take the second stored "Again".
      check(
        hermesTranscriptUserRowIndex(
          transcript: repeated,
          messages: drifted,
          index: 1,
        ),
      ).equals(0);
      check(
        hermesTranscriptUserRowIndex(
          transcript: repeated,
          messages: drifted,
          index: 3,
        ),
      ).equals(2);
    });

    test('a stored prompt matches only past its references', () {
      final transcript = [
        {
          'id': 1,
          'role': 'user',
          'content': '[User attached file: /tmp/notes.txt]\nSummarize',
        },
        {'id': 2, 'role': 'assistant', 'content': 'Done.'},
        // Another app's turn that merely contains the text.
        {'id': 3, 'role': 'user', 'content': 'Summarize it in French'},
      ];
      final chat = [
        _message('a', 'user', 'Summarize'),
        _message('b', 'assistant', 'Done.'),
        _message('c', 'user', 'Summarize'),
      ];

      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: chat,
          index: 0,
        ),
      ).equals(0);
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: chat,
          index: 2,
        ),
      ).isNull();

      // A reference the person typed is part of the turn: a turn without
      // it is another turn, which must not be taken for it.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {'id': 1, 'role': 'user', 'content': 'Read\n@file:src/main.dart'},
            {'id': 2, 'role': 'assistant', 'content': 'Done.'},
          ],
          messages: [
            _message('a', 'user', 'Read'),
            _message('b', 'assistant', 'Done.'),
          ],
          index: 0,
        ),
      ).isNull();

      // Out of place too: a turn sent without files is not a stored turn
      // of the same words with a file.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {'id': 1, 'role': 'user', 'content': 'Earlier, from another app'},
            {'id': 2, 'role': 'assistant', 'content': 'Yes.'},
            {
              'id': 3,
              'role': 'user',
              'content': 'Read\n@file:/home/owl/.hermes/attachments/report.txt',
            },
            {'id': 4, 'role': 'assistant', 'content': 'Done.'},
          ],
          messages: [
            _message('a', 'user', 'Read'),
            _message('b', 'assistant', 'Done.'),
          ],
          index: 0,
        ),
      ).isNull();

      // In its place too, a staged reference is a file: a turn without one
      // is another turn.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {
              'id': 1,
              'role': 'user',
              'content': 'Read\n@file:/home/owl/.hermes/attachments/report.txt',
            },
            {'id': 2, 'role': 'assistant', 'content': 'Done.'},
          ],
          messages: [
            _message('a', 'user', 'Read'),
            _message('b', 'assistant', 'Done.'),
          ],
          index: 0,
        ),
      ).isNull();

      // Other words with another file are not the turn sent with a PDF, and
      // neither are the same words with more typed after them.
      const report = [
        {
          'type': 'file',
          'source': 'hermes_desktop_file',
          'name': 'report.pdf',
          'content_type': 'application/pdf',
        },
      ];
      for (final stored in [
        'Summarize\nDifferent instructions\n'
            '@file:/home/owl/.hermes/attachments/notes.txt',
        'Summarize\nNo file',
      ]) {
        check(
          because: stored,
          hermesTranscriptUserRowIndex(
            transcript: [
              {'id': 1, 'role': 'user', 'content': stored},
              {'id': 2, 'role': 'assistant', 'content': 'Done.'},
            ],
            messages: [
              _message('a', 'user', 'Summarize').copyWith(files: report),
              _message('b', 'assistant', 'Done.'),
            ],
            index: 0,
          ),
        ).isNull();
      }

      // A file sent by reference, and one sent alone, as Hermes stores
      // them. The chat shows them as their words, so only the row each was
      // read from tells which row is theirs.
      final files = [
        {
          'id': 1,
          'role': 'user',
          'content':
              'Summarize\n@file:/home/owl/.hermes/attachments/tides.txt\n\n'
              '--- Attached Context ---\n\n📄 @file:/home/owl/.hermes/'
              'attachments/tides.txt (5 tokens)\n```\nHigh tide.\n```',
        },
        {'id': 2, 'role': 'assistant', 'content': 'Noon.'},
        {
          'id': 3,
          'role': 'user',
          'content':
              '@file:.hermes/attachments/ferry.txt\n\n'
              '--- Attached Context ---\n\n📄 @file:.hermes/attachments/'
              'ferry.txt (2 tokens)\n```\nNine.\n```',
        },
        {'id': 4, 'role': 'assistant', 'content': 'At nine.'},
        // A legacy gateway's PDF: its text after the words, then its pages.
        {
          'id': 5,
          'role': 'user',
          'content':
              'Explain\nQ3 revenue rose.\n'
              '@image:/home/owl/.hermes/images/pdf_p1_ab.png',
        },
        {'id': 6, 'role': 'assistant', 'content': 'It rose.'},
        {'id': 7, 'role': 'user', 'content': 'Thanks'},
      ];
      Map<String, dynamic> chip(String name) => {
        'type': 'file',
        'source': 'hermes_desktop_file',
        'name': name,
      };
      // A prompt read with a file chip shows less than its row stores, and
      // keeps that text beside it.
      ChatMessage readFrom(int row, ChatMessage message) => message.copyWith(
        metadata: {
          kHermesRowIdMeta: row,
          if (message.files != null)
            kHermesStoredPromptMeta: '${message.content}\n@file:stored',
        },
      );
      final shown = [
        readFrom(
          1,
          _message('a', 'user', 'Summarize').copyWith(
            files: [chip('tides.txt')],
          ),
        ),
        _message('b', 'assistant', 'Noon.'),
        readFrom(
          3,
          _message('c', 'user', '').copyWith(files: [chip('ferry.txt')]),
        ),
        _message('d', 'assistant', 'At nine.'),
        readFrom(
          5,
          _message('e', 'user', 'Explain').copyWith(
            files: [chip('report.pdf')],
          ),
        ),
        _message('f', 'assistant', 'It rose.'),
        readFrom(7, _message('g', 'user', 'Thanks')),
      ];
      for (final (index, row) in [(0, 0), (2, 2), (4, 4), (6, 6)]) {
        check(
          because: 'message $index',
          hermesTranscriptUserRowIndex(
            transcript: files,
            messages: shown,
            index: index,
          ),
        ).equals(row);
      }

      // Another device removed the file turn and sent the same words with
      // another file: the row this one was read from is gone, and the
      // words alone do not make the new row its own.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {
              'id': 9,
              'role': 'user',
              'content':
                  'Summarize\n@file:/home/owl/.hermes/attachments/ferries.txt',
            },
            {'id': 10, 'role': 'assistant', 'content': 'Noon.'},
          ],
          messages: shown.sublist(0, 2),
          index: 0,
        ),
      ).isNull();

      // Or sent the same words without a file: a turn read with files is
      // the row it was read from, or none.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {'id': 9, 'role': 'user', 'content': 'Summarize'},
            {'id': 10, 'role': 'assistant', 'content': 'Noon.'},
          ],
          messages: shown.sublist(0, 2),
          index: 0,
        ),
      ).isNull();
      // A plain turn sent again here (regenerated, edited) has a new row,
      // which its words still find.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {'id': 11, 'role': 'user', 'content': 'Thanks'},
          ],
          messages: [shown.last],
          index: 0,
        ),
      ).equals(0);

      // A picture turn shows all its row stores. Regenerated here, it has
      // a new row, which its words still find, as a plain turn's do.
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            {'id': 21, 'role': 'user', 'content': 'What bird is this?'},
            {'id': 22, 'role': 'assistant', 'content': 'A heron.'},
          ],
          messages: [
            _message('p', 'user', 'What bird is this?').copyWith(
              files: const [
                {
                  'type': 'image',
                  'source': 'hermes_inline',
                  'url': 'data:image/png;base64,iVBORw0KGgo=',
                },
              ],
              metadata: const {kHermesRowIdMeta: 19},
            ),
            _message('q', 'assistant', 'A heron.'),
          ],
          index: 0,
        ),
      ).equals(0);

      // A prompt that shows less than its row stored, sent again here
      // (regenerated): its new row stores the same text again, which the
      // text kept from the old row finds. A picture sent alone shows no
      // words and is stored with Hermes's caption; a typed reference is
      // stored with the context Hermes attached.
      const context =
          'Read @file:src/main.dart\n\n--- Attached Context ---\n\n'
          '📄 @file:src/main.dart (3 tokens)\n```\nvoid main() {}\n```';
      for (final (words, stored) in [
        ('', 'What do you see in this image?'),
        ('Read @file:src/main.dart', context),
      ]) {
        check(
          because: stored,
          hermesTranscriptUserRowIndex(
            transcript: [
              {'id': 21, 'role': 'user', 'content': stored},
              {'id': 22, 'role': 'assistant', 'content': 'A heron.'},
            ],
            messages: [
              _message('p', 'user', words).copyWith(
                metadata: {
                  kHermesRowIdMeta: 19,
                  kHermesStoredPromptMeta: stored,
                },
              ),
              _message('q', 'assistant', 'A heron.'),
            ],
            index: 0,
          ),
        ).equals(0);
      }

      // Sent with a file and not read back yet: not found until it is read,
      // as on main, where its row never equalled the words it shows.
      check(
        hermesTranscriptUserRowIndex(
          transcript: files,
          messages: [
            _message('a', 'user', 'Summarize').copyWith(
              files: [chip('tides.txt')],
            ),
            _message('b', 'assistant', 'Noon.'),
          ],
          index: 0,
        ),
      ).isNull();
    });

    test('an image turn is certain only with a text turn after it', () {
      final transcript = [
        {
          'id': 1,
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': 'https://hermes.example/other.png'},
            },
          ],
        },
        {'id': 2, 'role': 'assistant', 'content': 'A photo.'},
      ];
      // The chat's image may never have reached Hermes, and another app's
      // image turn sits at its place: nothing tells them apart.
      check(
        hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: [_message('u1', 'user', '')],
          index: 0,
        ),
      ).isNull();
      check(
        hermesTranscriptUserRowIndex(
          transcript: [
            ...transcript,
            {'id': 3, 'role': 'user', 'content': 'Thanks'},
          ],
          messages: [
            _message('u1', 'user', ''),
            _message('a1', 'assistant', 'A photo.'),
            _message('u2', 'user', 'Thanks'),
          ],
          index: 0,
        ),
      ).equals(0);
    });

    test('of several equal prompts none is certain when places drift', () {
      final repeated = [
        {'id': 1, 'role': 'user', 'content': 'Again'},
        {'id': 2, 'role': 'assistant', 'content': 'One'},
        {'id': 3, 'role': 'user', 'content': 'Again'},
        {'id': 4, 'role': 'assistant', 'content': 'Two'},
      ];
      // Two prompts on screen never reached the session: places no longer
      // line up, and the text matches twice.
      final drifted = [
        _message('a', 'user', 'Unsent one'),
        _message('b', 'user', 'Unsent two'),
        _message('c', 'user', 'Again'),
      ];
      // Newest in both is no proof: another app may have sent it since.
      check(
        hermesTranscriptUserRowIndex(
          transcript: repeated,
          messages: drifted,
          index: 2,
        ),
      ).isNull();
      check(
        hermesTranscriptUserRowIndex(
          transcript: repeated,
          messages: [...drifted, _message('d', 'user', 'Later')],
          index: 2,
        ),
      ).isNull();
    });
  });

  test('a cutting submit confirms the cut', () {
    check(
      hermesPromptSubmitParams(
        runtimeId: 'rt-1',
        text: 'Edited',
        truncateBeforeRowId: 15,
      ),
    ).deepEquals({
      'session_id': 'rt-1',
      'text': 'Edited',
      'truncate_before_row_id': 15,
      'confirm_truncate': true,
      'confirm_empty_truncate': true,
      'confirm_deep_truncate': true,
    });
    check(
      hermesPromptSubmitParams(runtimeId: 'rt-1', text: 'Plain').keys,
    ).deepEquals(['session_id', 'text']);
  });

  group('an edit sent into its Desktop session', () {
    Future<List<HermesRunEvent>> send(
      HermesDesktopApiService service,
      _Gateway gateway,
    ) async {
      final response = await service.streamDesktopResponse(
        HermesChatInput.text('And snacks?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
      );
      final events = response.events.toList();
      await _settle();
      gateway.finishTurn();
      return events.timeout(const Duration(seconds: 5));
    }

    test('cuts the transcript with the submit on the legacy wire', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));

      final events = await send(service, gateway);

      check(events.whereType<HermesRunError>()).isEmpty();
      final submit = gateway.calls('prompt.submit').single;
      check(submit['truncate_before_row_id']).equals(15);
      check(submit['confirm_truncate']).equals(true);
      check(submit['confirm_deep_truncate']).equals(true);
      check(gateway.calls('session.mutate')).isEmpty();
    });

    test('a gateway before v0.23 gets the cut without the deep '
        'confirmation it does not know', () async {
      final gateway = _Gateway();
      var submits = 0;
      gateway.handler = (method, params) {
        if (method == 'prompt.submit' && submits++ == 0) {
          throw const _Refusal(
            4000,
            'invalid params for prompt.submit: confirm_deep_truncate: '
            'extra inputs are not permitted',
          );
        }
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));

      final events = await send(service, gateway);

      check(events.whereType<HermesRunError>()).isEmpty();
      final sent = gateway.calls('prompt.submit');
      check(sent).length.equals(2);
      check(sent.last['truncate_before_row_id']).equals(15);
      check(sent.last.containsKey('confirm_deep_truncate')).isFalse();
    });

    test('rewinds as a session edit before the prompt on the canonical '
        'wire', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway, _Rest(_transcript));

      final events = await send(service, gateway);

      check(events.whereType<HermesRunError>()).isEmpty();
      final rewind = gateway.calls('session.mutate').single;
      check(rewind['operation']).equals('rewind');
      check(rewind['payload'] as Map).deepEquals({'target_message_id': 15});
      check(rewind['expected_revision']).equals(5);
      check(rewind['expected_generation']).equals(2);
      final methods = gateway.methods;
      check(
        methods.indexOf('session.mutate'),
      ).isLessThan(methods.indexOf('prompt.submit'));
      final submit = gateway.calls('prompt.submit').single;
      check(submit.containsKey('truncate_before_row_id')).isFalse();
    });

    // Chosen from an earlier read: a turn another app stored since then
    // was cut along with the edited one.
    test('a turn stored after the cut was chosen refuses it', () async {
      final gateway = _Gateway(authority: true);
      final rest = _Rest([
        ..._transcript,
        {'id': 17, 'role': 'user', 'content': 'And games?'},
        {'id': 18, 'role': 'assistant', 'content': 'Frisbee.'},
      ]);
      final service = _service(gateway, rest);

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('And snacks?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
        truncateSeenThroughRowId: 16,
      );
      final events = await response.events.toList().timeout(
        const Duration(seconds: 5),
      );

      check(events.whereType<HermesRunError>().single.message)
          .equals('The Hermes chat changed. Try again.');
      check(gateway.calls('session.mutate')).isEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    // Retried at fresh fences, the cut reached a turn stored meanwhile.
    test('a cut refused for changed fences is not sent again', () async {
      final gateway = _Gateway(authority: true);
      gateway.handler = (method, params) {
        if (method == 'session.mutate') {
          throw const _Refusal(4001, 'revision_conflict', {
            'reason': 'revision_conflict',
            'revision': 6,
          });
        }
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('And snacks?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
        truncateSeenThroughRowId: 16,
      );
      final events = await response.events.toList().timeout(
        const Duration(seconds: 5),
      );

      check(events.whereType<HermesRunError>().single.message)
          .equals('The Hermes chat changed. Try again.');
      check(gateway.calls('session.mutate')).length.equals(1);
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('an edit into a command that sends nothing cuts nothing', () async {
      final gateway = _Gateway(authority: true);
      gateway.handler = (method, params) =>
          method == 'slash.exec' ? {'output': 'Synthetic status.'} : null;
      final service = _service(gateway, _Rest(_transcript));

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('/status'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
      );
      final events = await response.events.toList().timeout(
        const Duration(seconds: 5),
      );

      check(events.whereType<HermesRunError>()).isEmpty();
      check(gateway.calls('slash.exec')).length.equals(1);
      check(gateway.calls('session.mutate')).isEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('an edit stopped while its command resolves cuts nothing',
        () async {
      final gateway = _Gateway(authority: true);
      final cancel = CancelToken();
      gateway.handler = (method, params) {
        if (method != 'slash.exec') return null;
        // Stopped while Hermes expands the command.
        cancel.cancel();
        return {'type': 'send', 'message': 'Expanded prompt'};
      };
      final service = _service(gateway, _Rest(_transcript));

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('/plan'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
        cancelToken: cancel,
      );
      await response.events.toList().timeout(const Duration(seconds: 5));
      await _settle();

      check(gateway.calls('session.mutate')).isEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    // Stopped while the fences were read, the edit still cut the turns it
    // replaces, and sent nothing in their place.
    test('an edit stopped while its fences are read cuts nothing', () async {
      final gateway = _Gateway(authority: true);
      final cancel = CancelToken();
      final rest = _Rest(_transcript)
        ..onRequest = (path) {
          if (path == '/api/sessions/stored-1/messages') cancel.cancel();
        };
      final service = _service(gateway, rest);

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('And snacks?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
        truncateSeenThroughRowId: 16,
        cancelToken: cancel,
      );
      await response.events.toList().timeout(const Duration(seconds: 5));
      await _settle();

      check(cancel.isCancelled).isTrue();
      check(gateway.calls('session.mutate')).isEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('a refused rewind sends no prompt', () async {
      final gateway = _Gateway(authority: true);
      gateway.handler = (method, params) {
        if (method == 'session.mutate') {
          throw const _Refusal(4009, 'session busy');
        }
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));

      final response = await service.streamDesktopResponse(
        HermesChatInput.text('And snacks?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
        truncateBeforeRowId: 15,
      );
      final events = await response.events.toList().timeout(
        const Duration(seconds: 5),
      );

      check(events.whereType<HermesRunError>()).isNotEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });
  });

  group('where a Desktop edit cuts', () {
    final conversation = markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_stored-1',
        title: 'Synthetic picnic',
        createdAt: DateTime(2026, 11, 7),
        updatedAt: DateTime(2026, 11, 7),
        metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-1'},
      ),
    );

    test('is the row the session stores for the replayed prompt', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final edited = [..._chat.take(2), _message('u2', 'user', 'Snacks?')];

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: edited,
        replayedUserIndex: 2,
        originalText: 'And drinks?',
      );

      check(target).isNotNull()
        ..has((t) => t.sessionId, 'sessionId').equals('stored-1')
        ..has((t) => t.rowId, 'rowId').equals(15);
    });

    test('a retried edit finds a turn whose new text was stored', () async {
      // The edit's replacement went out: the session stores the new text.
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks?'} : row,
      ];
      final service = _service(_Gateway(), _Rest(stored));
      final edited = [..._chat.take(2), _message('u2', 'user', 'Snacks?')];

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: edited,
        replayedUserIndex: 2,
        originalText: 'And drinks?',
      );

      check(target).isNotNull().has((t) => t.rowId, 'rowId').equals(15);
    });

    // After an edit went through, the turn's metadata still named the text
    // before it: a second edit looked for that text, or the new one, and
    // found neither.
    test('a second edit finds the text the first one stored', () async {
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks?'} : row,
      ];
      final service = _service(_Gateway(), _Rest(stored));
      final edited = [..._chat.take(2), _message('u2', 'user', 'Games?')];

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: edited,
        replayedUserIndex: 2,
        originalText: 'And drinks?',
        previousText: 'Snacks?',
      );

      check(target).isNotNull()
        ..has((t) => t.rowId, 'rowId').equals(15)
        ..has((t) => t.lastRowId, 'lastRowId').equals(16);
    });

    // The first text matched a later turn another app sent with it, the
    // second the edited turn itself: the first match won, and the edit cut
    // the wrong turn. A text the chat no longer shows now counts only at
    // the turn's place, so the edited turn is found.
    test('a text another app sent later counts only at the turn\'s place',
        () async {
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks?'} : row,
        {'id': 17, 'role': 'user', 'content': 'And drinks?'},
        {'id': 18, 'role': 'assistant', 'content': 'Water.'},
      ];
      final service = _service(_Gateway(), _Rest(stored));
      final edited = [..._chat.take(2), _message('u2', 'user', 'Games?')];

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: edited,
        replayedUserIndex: 2,
        originalText: 'And drinks?',
        previousText: 'Snacks?',
      );

      check(target).isNotNull()
        ..has((t) => t.rowId, 'rowId').equals(15)
        ..has((t) => t.lastRowId, 'lastRowId').equals(18);
    });

    // A plain regenerate passed only the text kept from before an edit: a
    // later turn sent with it matched alone, and the cut took that turn.
    test('a regenerate tries the text shown with the text kept before an '
        'edit', () async {
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks?'} : row,
        {'id': 17, 'role': 'user', 'content': 'And drinks?'},
        {'id': 18, 'role': 'assistant', 'content': 'Water.'},
      ];
      final service = _service(_Gateway(), _Rest(stored));
      final replayed = _message('u2', 'user', 'Snacks?').copyWith(
        metadata: const {kHermesStoredUserContentKey: 'And drinks?'},
      );
      final texts = hermesRewindCandidateTexts(replayed: replayed);
      check(texts.originalText).equals('And drinks?');
      check(texts.previousText).equals('Snacks?');

      // The kept text matches the later turn only out of place, which does
      // not count; the text shown is at the turn's place.
      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: [..._chat.take(2), replayed],
        replayedUserIndex: 2,
        originalText: texts.originalText,
        previousText: texts.previousText,
      );
      check(target?.rowId).equals(15);
      // An edit's own texts are kept as given.
      check(
        hermesRewindCandidateTexts(
          replayed: replayed,
          originalUserContent: 'A',
          previousUserContent: 'B',
        ),
      ).equals((originalText: 'A', previousText: 'B'));
      check(
        hermesRewindCandidateTexts(replayed: _message('u2', 'user', 'X')),
      ).equals((originalText: null, previousText: null));
    });

    // The text kept from before an edit (its clean-up not yet done) was the
    // only match once another app replaced the edited turn: a later turn it
    // sent with that text was cut, with its reply.
    test('a kept text that matches only a later turn refuses the cut',
        () async {
      final stored = [
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': 'Snacks from elsewhere?'} : row,
        {'id': 17, 'role': 'user', 'content': 'And drinks?'},
        {'id': 18, 'role': 'assistant', 'content': 'Water.'},
      ];
      final service = _service(_Gateway(), _Rest(stored));
      final replayed = _message('u2', 'user', 'Snacks?').copyWith(
        metadata: const {kHermesStoredUserContentKey: 'And drinks?'},
      );
      final texts = hermesRewindCandidateTexts(replayed: replayed);

      await check(
        hermesDesktopRewindTarget(
          service: service,
          conversation: conversation,
          messages: [..._chat.take(2), replayed],
          replayedUserIndex: 2,
          originalText: texts.originalText,
          previousText: texts.previousText,
        ),
      ).throws<StateError>(
        (it) => it
            .has((error) => error.message, 'message')
            .contains('could not be found'),
      );
    });

    test('a turn that never reached the session is only sent again', () async {
      final service = _service(_Gateway(), _Rest(_transcript));
      final retried = [..._chat, _message('u3', 'user', 'Lost on the way')];

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: retried,
        replayedUserIndex: 4,
      );

      check(target).isNotNull().has((t) => t.rowId, 'rowId').isNull();
    });

    test('a prompt kept off a model switch does not move the cut', () async {
      final service = _service(_Gateway(), _Rest(_transcript));

      final regenerated = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: _keptChat,
        replayedUserIndex: 4,
      );
      check(regenerated).isNotNull().has((t) => t.rowId, 'rowId').equals(15);

      final edited = [
        ..._keptChat.take(4),
        _message('u2', 'user', 'Snacks?'),
        _message('a2', 'assistant', 'Lemonade.'),
        _message('u3', 'user', 'Thanks'),
        _message('a3', 'assistant', 'Enjoy.'),
      ];
      final rest = _Rest([
        ..._transcript,
        {'id': 17, 'role': 'user', 'content': 'Thanks'},
        {'id': 18, 'role': 'assistant', 'content': 'Enjoy.'},
      ]);
      final editTarget = await hermesDesktopRewindTarget(
        service: _service(_Gateway(), rest),
        conversation: conversation,
        messages: edited,
        replayedUserIndex: 4,
        originalText: 'And drinks?',
      );
      check(editTarget).isNotNull().has((t) => t.rowId, 'rowId').equals(15);
    });

    test('regenerating a kept note cuts the turns sent after it', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));
      final container = await _turnContainer(service, _keptChat);

      await regenerateHistoricalMessageById(container, 'k2');

      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('And drinks?');
      // The second turn left the chat, so it leaves the session too.
      check(submit['truncate_before_row_id']).equals(15);

      // Another app changed an earlier turn: the turns kept before the note
      // are not the session's, so nothing is cut or sent.
      final changed = _Gateway();
      changed.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(changed.finishTurn);
        return null;
      };
      final changedContainer = await _turnContainer(
        _service(
          changed,
          _Rest([
            for (final row in _transcript)
              row['id'] == 11 ? {...row, 'content': 'Plan another picnic'} : row,
            {'id': 17, 'role': 'user', 'content': 'Thanks'},
            {'id': 18, 'role': 'assistant', 'content': 'Enjoy.'},
          ]),
        ),
        [
          ..._chat,
          _message('k1', 'user', 'And ice?'),
          _message('k2', 'assistant', '').copyWith(
            metadata: const {kHermesModelSwitchKeptKey: true},
          ),
        ],
      );
      await check(
        regenerateHistoricalMessageById(changedContainer, 'k2'),
      ).throws<StateError>();
      check(changed.calls('prompt.submit')).isEmpty();
    });

    test('a kept prompt whose replay Hermes never took stays unsent',
        () async {
      final gateway = _Gateway();
      var submits = 0;
      gateway.handler = (method, params) {
        if (method != 'prompt.submit') return null;
        if (submits++ == 0) throw const _Refusal(5000, 'Synthetic failure.');
        scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));
      // Kept with other words than the turn sent after it.
      final container = await _turnContainer(service, [
        for (final message in _keptChat)
          message.id == 'k1' ? message.copyWith(content: 'And ice?') : message,
      ]);

      await regenerateHistoricalMessageById(container, 'k2');
      check(container.read(chatMessagesProvider).last.error).isNotNull();

      // Sent again, it still cuts the turn that left the chat.
      await regenerateMessage(container, 'And ice?', null);

      final retried = gateway.calls('prompt.submit').last;
      check(gateway.calls('prompt.submit')).length.equals(2);
      check(retried['text']).equals('And ice?');
      check(retried['truncate_before_row_id']).equals(15);
      // Taken by Hermes now, the prompt counts as sent.
      check(
        container.read(chatMessagesProvider).last.metadata?[
          kHermesModelSwitchKeptKey
        ],
      ).isNull();

      // An edit that fails before its cut, as Hermes cannot resume the
      // session, leaves the edited prompt unsent too: sent again, it is not
      // matched to a later turn with the same words.
      final edits = _Gateway();
      var resumable = false;
      edits.handler = (method, params) {
        if (method == 'session.resume' && !resumable) {
          throw const _Refusal(5000, 'Synthetic failure.');
        }
        if (method == 'prompt.submit') scheduleMicrotask(edits.finishTurn);
        return null;
      };
      final editContainer = await _turnContainer(
        _service(
          edits,
          _Rest([
            ..._transcript,
            {'id': 17, 'role': 'user', 'content': 'Thanks'},
            {'id': 18, 'role': 'assistant', 'content': 'Enjoy.'},
          ]),
        ),
        [
          for (final message in _keptChat)
            message.id == 'k1' ? message.copyWith(content: 'And ice?') : message,
          _message('u3', 'user', 'Thanks'),
          _message('a3', 'assistant', 'Enjoy.'),
        ],
      );
      await regenerateEditedHermesUserMessage(
        editContainer,
        messageId: 'k1',
        content: 'Thanks',
      );
      check(edits.calls('prompt.submit')).isEmpty();
      check(editContainer.read(chatMessagesProvider).last.error).isNotNull();

      resumable = true;
      await regenerateMessage(editContainer, 'Thanks', null);

      final edited = edits.calls('prompt.submit').single;
      check(edited['text']).equals('Thanks');
      check(edited['truncate_before_row_id']).equals(15);
    });

    test('a kept prompt Hermes took after a stop counts as sent', () async {
      final gateway = _Gateway()..holdSubmit = Completer<void>();
      final rest = _Rest(_transcript);
      final submitted = Completer<void>();
      gateway.handler = (method, params) {
        if (method != 'prompt.submit') return null;
        submitted.complete();
        // Stored as Hermes takes it.
        rest.transcript = [
          ...rest.transcript,
          {'id': 17, 'role': 'user', 'content': 'And ice?'},
        ];
        return null;
      };
      final service = _service(gateway, rest);
      final container = await _turnContainer(service, [
        ..._chat,
        _message('k1', 'user', 'And ice?'),
        _message('k2', 'assistant', '').copyWith(
          metadata: const {kHermesModelSwitchKeptKey: true},
        ),
      ]);

      final replay = regenerateMessage(container, 'And ice?', null);
      await submitted.future;
      check(gateway.calls('prompt.submit')).length.equals(1);
      // Stopped while Hermes has not answered the submit yet, which it then
      // takes.
      await container.read(stopGenerationSettledProvider)();
      gateway.holdSubmit!.complete();
      await replay;

      check(
        container.read(chatMessagesProvider).last.metadata?[
          kHermesModelSwitchKeptKey
        ],
      ).isNull();
      check(await undoLastHermesTurn(container)).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
    });

    test('editing a kept prompt cuts the turns sent after it', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final service = _service(
        gateway,
        _Rest([
          ..._transcript,
          {'id': 17, 'role': 'user', 'content': 'Thanks'},
          {'id': 18, 'role': 'assistant', 'content': 'Enjoy.'},
        ]),
      );
      // Kept with other words than the turn sent after it.
      final container = await _turnContainer(service, [
        for (final message in _keptChat)
          message.id == 'k1' ? message.copyWith(content: 'And ice?') : message,
        _message('u3', 'user', 'Thanks'),
        _message('a3', 'assistant', 'Enjoy.'),
      ]);

      // The edited words match a later stored turn, not the kept prompt.
      await regenerateEditedHermesUserMessage(
        container,
        messageId: 'k1',
        content: 'Thanks',
      );

      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('Thanks');
      check(submit['truncate_before_row_id']).equals(15);
    });

    // A prompt read from the session carries the row it was read from and
    // the text stored there. Edited, it is that prompt no more: neither is
    // carried into the edited message, whose own words are what a replayed
    // history gives the model.
    test('an edited prompt forgets the row and the text it was read with',
        () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final container = await _turnContainer(
        _service(gateway, _Rest(_transcript)),
        [
          for (final message in _chat)
            message.id == 'u2'
                ? message.copyWith(
                    metadata: const {
                      kHermesRowIdMeta: 15,
                      kHermesStoredPromptMeta: 'And drinks?\n@file:menu.txt',
                    },
                  )
                : message,
        ],
      );

      await regenerateEditedHermesUserMessage(
        container,
        messageId: 'u2',
        content: 'Snacks?',
      );

      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('Snacks?');
      check(submit['truncate_before_row_id']).equals(15);
      final edited = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'u2');
      check(edited.content).equals('Snacks?');
      check(edited.metadata?[kHermesStoredPromptMeta]).isNull();
    });

    // The turn before it was sent with a file: its row holds what Hermes
    // added, the chat shows its words, and only the rows the messages were
    // read from say which turn is which.
    test('a prompt after a file turn is edited at its own row', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final container = await _turnContainer(
        _service(
          gateway,
          _Rest([
            for (final row in _transcript)
              row['id'] == 11
                  ? {
                      ...row,
                      'content':
                          'Plan a synthetic picnic\n'
                          '@file:/home/owl/.hermes/attachments/menu.txt',
                    }
                  : row,
          ]),
        ),
        [
          _chat[0].copyWith(
            files: const [
              {
                'type': 'file',
                'source': 'hermes_desktop_file',
                'name': 'menu.txt',
              },
            ],
            metadata: const {kHermesRowIdMeta: 11},
          ),
          _chat[1],
          _chat[2].copyWith(metadata: const {kHermesRowIdMeta: 15}),
          _chat[3],
        ],
      );

      await regenerateEditedHermesUserMessage(
        container,
        messageId: 'u2',
        content: 'Snacks?',
      );

      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('Snacks?');
      check(submit['truncate_before_row_id']).equals(15);
    });

    // The chat holds a question the session never stored, so the edited
    // prompt's place in the chat is not its place in the session: the row
    // it was read from still says where the edit cuts.
    test('a prompt after a question the session lacks is edited at its row',
        () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final container = await _turnContainer(
        _service(gateway, _Rest(_transcript)),
        [
          ..._chat.take(2),
          _message('x1', 'user', 'Only asked here'),
          _message('x2', 'assistant', 'Only answered here.'),
          _chat[2].copyWith(metadata: const {kHermesRowIdMeta: 15}),
          _chat[3],
        ],
      );

      await regenerateEditedHermesUserMessage(
        container,
        messageId: 'u2',
        content: 'Snacks?',
      );

      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('Snacks?');
      check(submit['truncate_before_row_id']).equals(15);
    });

    test('a stored turn that cannot be told apart is not sent uncut', () async {
      final service = _service(_Gateway(), _Rest(_transcript));
      final drifted = [
        ..._chat.take(2),
        _message('u2', 'user', 'Something else entirely'),
      ];

      await check(
        hermesDesktopRewindTarget(
          service: service,
          conversation: conversation,
          messages: drifted,
          replayedUserIndex: 2,
        ),
      ).throws<StateError>();
    });

    test('reads the session as it is now, not a longer earlier read', () async {
      final rest = _Rest(_transcript);
      final service = _service(_Gateway(), rest);
      await service.getSessionMessages('stored-1');
      // Another app undid the second turn.
      rest.transcript = _transcript.take(4).toList();

      final target = await hermesDesktopRewindTarget(
        service: service,
        conversation: conversation,
        messages: _chat,
        replayedUserIndex: 2,
      );

      check(target).isNotNull().has((t) => t.rowId, 'rowId').isNull();
    });

    test('the API server replays its history instead', () async {
      check(
        await hermesDesktopRewindTarget(
          service: null,
          conversation: conversation,
          messages: _chat,
          replayedUserIndex: 2,
        ),
      ).isNull();
    });
  });

  group('a chat showing only its newest page', () {
    // The page of [_transcript] from its second question on, as a chat opens
    // on it: the earlier turn, with its tool call, is not read yet.
    final page = [
      _message('u2', 'user', 'And drinks?').copyWith(
        metadata: const {
          kHermesRowIdMeta: 15,
          kHermesEarlierHistoryPendingMeta: true,
        },
      ),
      _message('a2', 'assistant', 'Lemonade.').copyWith(
        metadata: const {kHermesRowIdMeta: 16},
      ),
    ];
    List<ChatMessage> wholeChat() => hermesMessagesToChatMessages([
      for (final row in _transcript) Map<String, dynamic>.from(row),
    ]);

    test('cuts nothing by the turns it shows: a retry, an edit, an undo and '
        'a branch wait for the earlier messages, and refuse without them',
        () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      // Hermes answers every read, but no longer holds the page's first row
      // (another app changed the history): the earlier messages can't be
      // put before it, and the page's turns are all there is to count.
      final unjoined = [
        page.first.copyWith(
          metadata: {...?page.first.metadata, kHermesRowIdMeta: 99},
        ),
        ...page.skip(1),
      ];
      final container = await _turnContainer(service, unjoined);

      await check(
        hermesDesktopRewindTarget(
          service: service,
          conversation: _picnic,
          messages: unjoined,
          replayedUserIndex: 0,
        ),
      ).throws<HermesHistoryIncomplete>();
      await check(
        regenerateMessage(container, 'And drinks?', null),
      ).throws<HermesHistoryIncomplete>();
      await check(
        regenerateEditedHermesUserMessage(
          container,
          messageId: 'u2',
          content: 'And iced tea?',
        ),
      ).throws<HermesHistoryIncomplete>();
      await check(
        undoLastHermesTurn(container),
      ).throws<HermesHistoryIncomplete>();
      await check(
        container
            .read(hermesSessionsProvider.notifier)
            .branchFromMessage(
              sessionId: 'stored-1',
              title: 'Synthetic picnic',
              messages: unjoined,
              index: 1,
            ),
      ).throws<HermesHistoryIncomplete>();

      // Nothing was cut, sent or copied, and the chat is as it was.
      for (final method in [
        'prompt.submit',
        'session.mutate',
        'session.undo',
        'session.branch',
      ]) {
        check(gateway.calls(method)).isEmpty();
      }
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u2', 'a2']);
      check(
        container.read(hermesEarlierHistoryProvider)?.status,
      ).equals(HermesEarlierHistoryStatus.failed);

      // Its first question deleted, what is left is still only the page.
      await deleteChatMessageGroup(container, ['u2']);
      final left = container.read(chatMessagesProvider);
      check(hermesEarlierHistoryPending(left)).isTrue();
      await check(
        hermesDesktopRewindTarget(
          service: service,
          conversation: _picnic,
          messages: left,
          replayedUserIndex: 0,
        ),
      ).throws<HermesHistoryIncomplete>();

      // Emptied, it would forget it is only a page: the rest is read first
      // (its first message now is a row Hermes holds), and the delete
      // applies to the whole chat.
      await deleteChatMessageGroup(container, ['a2']);
      final whole = container.read(chatMessagesProvider);
      check(hermesEarlierHistoryPending(whole)).isFalse();
      check(whole.map((message) => message.content)).deepEquals([
        for (final message in wholeChat())
          if (message.content != 'Lemonade.') message.content,
      ]);
    });

    test('a retry that fails once its earlier messages are in puts its '
        'answer back', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = await _turnContainer(service, page);
      // Hermes is reachable for the earlier messages, not for the read after.
      rest.onRequest = (path) {
        final pending = hermesEarlierHistoryPending(
          container.read(chatMessagesProvider),
        );
        if (path.endsWith('/messages') && !pending) {
          throw StateError('Synthetic outage.');
        }
      };

      await check(
        regenerateHistoricalMessageById(container, 'a2'),
      ).throws<Object>();

      final shown = container.read(chatMessagesProvider);
      check(
        shown.map((message) => message.content),
      ).deepEquals(wholeChat().map((message) => message.content));
      check(shown.skip(shown.length - 2).map((message) => message.id))
          .deepEquals(['u2', 'a2']);
      check(shown.last.metadata?['archivedVariant']).isNull();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('once its earlier messages are in, a branch counts from the '
        "session's first turn", () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, page);

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: page,
            index: 1,
          );

      check(branch).isNotNull();
      // Every visible row through the last reply, not the page's two.
      check(gateway.calls('session.branch').single['count']).equals(4);
      check(
        container.read(chatMessagesProvider),
      ).length.equals(wholeChat().length);
    });

    test('the earlier messages go before the page, which keeps its ids; the '
        'turn before it, tool call and all, is as a whole read shows it', () {
      final whole = [
        for (final row in _transcript) Map<String, dynamic>.from(row),
      ];

      final filled = prependHermesEarlierHistory(
        shown: page,
        whole: whole,
        map: hermesMessagesToChatMessages,
      )!;

      final earlier = wholeChat().length - page.length;
      check(
        filled.skip(earlier).map((message) => message.id),
      ).deepEquals(['u2', 'a2']);
      check(hermesEarlierHistoryPending(filled)).isFalse();
      check(
        filled.map((message) => (message.role, message.content)),
      ).deepEquals(
        wholeChat().map((message) => (message.role, message.content)),
      );
      check(
        filled[1].statusHistory.length,
      ).equals(wholeChat()[1].statusHistory.length);
      // A history that no longer holds the page's first row joins nothing.
      check(
        prependHermesEarlierHistory(
          shown: page,
          whole: whole.where((row) => row['id'] != 15).toList(),
          map: hermesMessagesToChatMessages,
        ),
      ).isNull();
    });

    test('shows its page while the earlier messages are read, then puts '
        'them before it', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, page);
      final held = Completer<void>();
      rest.hold = held;

      final filling = container
          .read(hermesEarlierHistoryProvider.notifier)
          .fill();
      await _settle();
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u2', 'a2']);
      check(
        container.read(hermesEarlierHistoryProvider)?.status,
      ).equals(HermesEarlierHistoryStatus.loading);

      held.complete();
      check(await filling).isTrue();
      final shown = container.read(chatMessagesProvider);
      check(shown).length.equals(wholeChat().length);
      check(
        shown.skip(shown.length - page.length).map((message) => message.id),
      ).deepEquals(['u2', 'a2']);
      check(hermesEarlierHistoryPending(shown)).isFalse();
      check(
        container.read(activeConversationProvider)?.messages,
      ).isNotNull().length.equals(wholeChat().length);
      check(container.read(hermesEarlierHistoryProvider)).isNull();
    });
  });

  group('a branch from a reply', () {
    final transcript = [
      for (final row in _transcript) Map<String, dynamic>.from(row),
    ];

    test('keeps the whole turn the reply belongs to', () {
      final first = hermesBranchCut(
        transcript: transcript,
        messages: _chat,
        index: 1,
      );
      // Rows 11-14: the prompt, the tool call and its result, the answer.
      check(first).isNotNull()
        ..has((cut) => cut.end, 'end').equals(4)
        ..has((cut) => cut.throughRowId, 'throughRowId').equals(14)
        // A legacy branch counts only user and assistant rows with text.
        ..has((cut) => cut.visibleCount, 'visibleCount').equals(2);
      final last = hermesBranchCut(
        transcript: transcript,
        messages: _chat,
        index: 3,
      );
      check(last).isNotNull()
        ..has((cut) => cut.end, 'end').equals(6)
        ..has((cut) => cut.throughRowId, 'throughRowId').equals(16)
        ..has((cut) => cut.visibleCount, 'visibleCount').equals(4);
      // From a model switch kept: the turn before it, its prompt never sent.
      check(
        hermesBranchCut(transcript: transcript, messages: _keptChat, index: 3),
      ).isNotNull()
        ..has((cut) => cut.end, 'end').equals(4)
        ..has((cut) => cut.throughRowId, 'throughRowId').equals(14);
    });

    test('a legacy branch counts the rows Hermes keeps', () {
      check(
        hermesLegacyBranchKeepsRow({
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': 'https://hermes.example/photo.png'},
            },
          ],
        }),
      ).isTrue();
      check(
        hermesLegacyBranchKeepsRow({
          'role': 'user',
          'content': [
            {'type': 'input_audio'},
          ],
        }),
      ).isTrue();
      check(
        hermesLegacyBranchKeepsRow({'role': 'assistant', 'content': '  '}),
      ).isFalse();
      check(
        hermesLegacyBranchKeepsRow({
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': ' '},
          ],
        }),
      ).isFalse();
      // Hermes reads `role` as written.
      check(
        hermesLegacyBranchKeepsRow({'role': 'User', 'content': 'Hi'}),
      ).isFalse();
      check(
        hermesLegacyBranchKeepsRow({'author': 'user', 'content': 'Hi'}),
      ).isFalse();
      check(
        hermesLegacyBranchKeepsRow({'role': 'tool', 'content': 'ok'}),
      ).isFalse();

      final withPhoto = [
        {
          'id': 1,
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': 'https://hermes.example/photo.png'},
            },
          ],
        },
        {'id': 2, 'role': 'assistant', 'content': 'A synthetic photo.'},
        {'id': 3, 'role': 'user', 'content': 'Thanks'},
        {'id': 4, 'role': 'assistant', 'content': 'Welcome.'},
      ];
      check(
        hermesBranchCut(
          transcript: withPhoto,
          messages: [
            _message('u1', 'user', ''),
            _message('a1', 'assistant', 'A synthetic photo.'),
            _message('u2', 'user', 'Thanks'),
            _message('a2', 'assistant', 'Welcome.'),
          ],
          index: 1,
        ),
      ).isNotNull().has((cut) => cut.visibleCount, 'visibleCount').equals(2);
    });

    test('is counted on the legacy wire', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));

      final branch = await service.branchSession(
        'stored-1',
        count: 2,
        throughRowId: 14,
      );

      check(branch).equals('stored-2');
      final params = gateway.calls('session.branch').single;
      check(params['count']).equals(2);
      // The legacy contract refuses keys it does not know.
      check(params.containsKey('through_message_id')).isFalse();
    });

    test('ends at a row on the canonical wire', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway, _Rest(_transcript));

      final branch = await service.branchSession(
        'stored-1',
        count: 2,
        throughRowId: 14,
      );

      check(branch).equals('stored-2');
      final edit = gateway.calls('session.mutate').single;
      check(edit['operation']).equals('branch');
      check(edit['payload'] as Map).deepEquals({'through_message_id': 14});
    });

    test('a Desktop chat branches on its server', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      check(branch).isNotNull()
        ..has((b) => b.session.id, 'id').equals('stored-2')
        ..has((b) => b.transcript, 'transcript').isNull();
      check(gateway.calls('session.branch').single['count']).equals(2);
    });

    // A branch chosen again while the first was made created a second
    // copy on the server, and only one of them opened.
    test('a second branch while one is made does nothing', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, _chat);
      final held = rest.hold = Completer<void>();
      Future<Object?> branch() => container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      final first = branch();
      await _settle();
      check(await branch()).isNull();
      held.complete();

      check(await first).isNotNull();
      check(gateway.calls('session.branch')).length.equals(1);
    });

    test('a branch made while the connection changed is not opened', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final connection = NotifierProvider<_Connection, HermesBackendService?>(
        () => _Connection(service),
      );
      final container = _chatContainer(
        service,
        _chat,
        connection: connection,
      );
      rest.onRequest = (path) {
        if (path == '/api/sessions/stored-2') {
          container
              .read(connection.notifier)
              .use(_service(_Gateway(), _Rest(_transcript)));
        }
      };

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      check(gateway.calls('session.branch')).length.equals(1);
      check(branch).isNull();
      // It stayed on the server the user left, in that connection's list.
      check(rest.requests).contains('DELETE /api/sessions/stored-2');
    });

    test('a branch whose connection changed as it was made is removed',
        () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final connection = NotifierProvider<_Connection, HermesBackendService?>(
        () => _Connection(service),
      );
      final container = _chatContainer(
        service,
        _chat,
        connection: connection,
      );
      gateway.handler = (method, params) {
        if (method == 'session.branch') {
          container
              .read(connection.notifier)
              .use(_service(_Gateway(), _Rest(_transcript)));
        }
        return null;
      };

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      check(branch).isNull();
      check(rest.requests).contains('DELETE /api/sessions/stored-2');
      // Never read: the branch is not opened.
      check(
        rest.requests,
      ).not((it) => it.contains('GET /api/sessions/stored-2'));
    });

    test('a Desktop branch keeps the document cards of the rows it '
        'copied', () async {
      const envelope = '<<<BEGIN_HERMES_UNTRUSTED_REFERENCE_1>>>notes';
      const prompt = 'Summarize\n\n$envelope';
      final rest = _Rest([
        {'id': 'm1', 'role': 'user', 'content': prompt},
        {'id': 'm2', 'role': 'assistant', 'content': 'Synthetic summary.'},
        {'id': 'm3', 'role': 'user', 'content': 'Shorter?'},
        {'id': 'm4', 'role': 'assistant', 'content': 'Yes.'},
      ]);
      rest.others['stored-2'] = [
        {'id': 'b1', 'role': 'user', 'content': prompt},
        {'id': 'b2', 'role': 'assistant', 'content': 'Synthetic summary.'},
      ];
      final service = _service(_Gateway(), rest);
      final chat = [
        _message('u1', 'user', 'Summarize'),
        _message('a1', 'assistant', 'Synthetic summary.'),
        _message('u2', 'user', 'Shorter?'),
        _message('a2', 'assistant', 'Yes.'),
      ];
      final container = _chatContainer(service, chat);
      final identity = HermesLocalDocumentTrustStore.connectionIdentity(
        endpointIdentity: HermesConfigController.connectionEndpoint(
          'https://hermes.example',
        )!,
        principalId: container
            .read(hermesConfigProvider.notifier)
            .documentTrustPrincipalId(),
      );
      await HermesLocalDocumentTrustStore.remember(
        connectionIdentity: identity,
        sessionId: 'stored-1',
        messageId: 'm1',
        promptText: prompt,
        documentEnvelopes: const [envelope],
      );

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic notes',
            messages: chat,
            index: 1,
          );

      check(branch).isNotNull();
      check(
        HermesLocalDocumentTrustStore.trustedDocumentKeys(
          connectionIdentity: identity,
          sessionId: 'stored-2',
        ),
      ).isNotEmpty();
    });

    test('an API server chat opens a new session with the transcript '
        'through the reply, not a fork', () async {
      final service = _RestTranscript();
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final copiedHistory = HermesCopiedHistoryStore(database);
      final container = _chatContainer(
        service,
        _chat,
        copiedHistory: copiedHistory,
      );

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      check(branch).isNotNull()
        ..has((b) => b.session.id, 'id').equals('api_copy')
        ..has((b) => b.session.title, 'title').equals('Synthetic picnic');
      // Saved here, so a branch left before it opens keeps them.
      check(branch!.transcript).isNull();
      final identity = HermesLocalDocumentTrustStore.connectionIdentity(
        endpointIdentity: HermesConfigController.connectionEndpoint(
          'https://hermes.example',
        )!,
        principalId: container
            .read(hermesConfigProvider.notifier)
            .documentTrustPrincipalId(),
      );
      check(
        (await copiedHistory.load(
          connectionIdentity: identity,
          sessionId: 'api_copy',
        ))?.map((row) => row['id']).toList(),
      ).isNotNull().deepEquals([11, 12, 13, 14]);
      // Untitled: Hermes refuses a second session with the same title.
      check(service.created).deepEquals([null]);
      check(service.forks).equals(0);
      check(service.deleted).isEmpty();
    });

    // A branch whose connection changed once its copy was made returned
    // nothing, but left the copy on the server and its history here.
    test('an API server branch made while the connection changed is removed',
        () async {
      final service = _RestTranscript();
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final copiedHistory = HermesCopiedHistoryStore(database);
      final connection = NotifierProvider<_Connection, HermesBackendService?>(
        () => _Connection(service),
      );
      final container = _chatContainer(
        service,
        _chat,
        connection: connection,
        copiedHistory: copiedHistory,
      );
      final identity = HermesLocalDocumentTrustStore.connectionIdentity(
        endpointIdentity: HermesConfigController.connectionEndpoint(
          'https://hermes.example',
        )!,
        principalId: container
            .read(hermesConfigProvider.notifier)
            .documentTrustPrincipalId(),
      );
      service.onCreated = () =>
          container.read(connection.notifier).use(_RestTranscript());

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: _chat,
            index: 1,
          );

      check(branch).isNull();
      check(service.deleted).deepEquals(['api_copy']);
      check(
        await copiedHistory.load(
          connectionIdentity: identity,
          sessionId: 'api_copy',
        ),
      ).isNull();
    });

    test('an API server branch whose newest reply alone outgrows the '
        'device is removed', () async {
      final huge = 'x' * (1024 * 1024 + 16);
      final service = _RestTranscript([
        {'id': 11, 'role': 'user', 'content': 'Write it all out'},
        {'id': 12, 'role': 'assistant', 'content': huge},
      ]);
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final chat = [
        _message('u1', 'user', 'Write it all out'),
        _message('a1', 'assistant', huge),
      ];
      final container = _chatContainer(
        service,
        chat,
        copiedHistory: HermesCopiedHistoryStore(database),
      );

      await check(
        container
            .read(hermesSessionsProvider.notifier)
            .branchFromMessage(
              sessionId: 'stored-1',
              title: 'Synthetic essay',
              messages: chat,
              index: 1,
            ),
      ).throws<StateError>();
      check(service.deleted).deepEquals(['api_copy']);
    });

    test('an API server branch whose history cannot be kept is removed',
        () async {
      final service = _RestTranscript();
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      await database.customSelect('SELECT 1').get();
      await database.customStatement('PRAGMA query_only = ON');
      final container = _chatContainer(
        service,
        _chat,
        copiedHistory: HermesCopiedHistoryStore(database),
      );

      await check(
        container
            .read(hermesSessionsProvider.notifier)
            .branchFromMessage(
              sessionId: 'stored-1',
              title: 'Synthetic picnic',
              messages: _chat,
              index: 1,
            ),
      ).throws<Object>();
      check(service.deleted).deepEquals(['api_copy']);
    });
  });

  group('undoing the last turn', () {
    test('is a session undo on the legacy wire', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));

      check(await service.undoLastTurn('stored-1')).isTrue();
      check(gateway.calls('session.undo').single['session_id']).equals('rt-1');
    });

    test('rewinds to the last prompt on the canonical wire', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway, _Rest(_transcript));

      check(await service.undoLastTurn('stored-1')).isTrue();
      final edit = gateway.calls('session.mutate').single;
      check(edit['operation']).equals('rewind');
      check(edit['payload'] as Map).deepEquals({'target_message_id': 15});
      check(gateway.calls('session.undo')).isEmpty();
    });

    test('a chat reopened while it was undone reads its transcript again',
        () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);
      final reopened = [
        for (final message in _chat) message.copyWith(id: 'r-${message.id}'),
      ];
      gateway.handler = (method, params) {
        if (method != 'session.undo') return null;
        // Opened again from the list while Hermes undoes the turn.
        container.read(chatMessagesProvider.notifier).setMessages(reopened);
        return null;
      };
      final reloads = <String>[];
      service.transcriptChanges.listen(reloads.add);

      check(await undoLastHermesTurn(container)).isTrue();
      await _settle();

      check(reloads).contains('stored-1');
      check(container.read(chatMessagesProvider)).deepEquals(reopened);
      // That read is shorter than the chat shows, and is taken as it is.
      check(service.takeShortenedTranscript('stored-1')).isTrue();
      check(service.takeShortenedTranscript('stored-1')).isFalse();
    });

    test('drops the turn from the chat and the session', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);

      check(await undoLastHermesTurn(container)).isTrue();

      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1']);
      check(
        container.read(activeConversationProvider)!.messages.length,
      ).equals(2);
    });

    // Hermes keeps a reply run here as a recovery bridge, and setting the
    // chat's messages brings back any reply of its runs they lack.
    test('the only turn, answered here, leaves the chat empty', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final rest = _Rest(_transcript.take(4).toList());
      final service = _service(gateway, rest);
      final container = await _turnContainer(
        service,
        _chat.take(2).toList(),
        runMessages: true,
      );
      await regenerateMessage(container, 'Plan a synthetic picnic', null);
      check(container.read(chatMessagesProvider)).length.equals(2);
      rest.transcript = [
        _transcript[0],
        {'id': 17, 'role': 'assistant', 'content': 'Synthetic reply.'},
      ];

      check(await undoLastHermesTurn(container)).isTrue();

      check(gateway.calls('session.undo')).length.equals(1);
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(activeConversationProvider)!.messages).isEmpty();
    });

    test('a last turn that never reached the session leaves only the '
        'chat', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, [
        ..._chat,
        _message('u3', 'user', 'Lost on the way'),
        _message('a3', 'assistant', ''),
      ]);

      check(await undoLastHermesTurn(container)).isTrue();

      check(gateway.calls('session.undo')).isEmpty();
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1', 'u2', 'a2']);
    });

    test('a prompt kept off a model switch does not hide the last turn',
        () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _keptChat);

      check(await undoLastHermesTurn(container)).isTrue();

      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1', 'k1', 'k2']);
    });

    test('a regenerate kept off a model switch leaves its stored turn in '
        'place', () async {
      final gateway = _Gateway()
        ..handler = (method, params) =>
            method == 'config.set' && params['key'] == 'model'
            ? {'confirm_required': true}
            : null;
      final service = _service(
        gateway,
        _Rest(_transcript),
        confirmModelSwitch: (_) async => false,
      );
      final container = await _turnContainer(service, _chat);

      await regenerateMessage(container, 'And drinks?', null);

      check(gateway.calls('prompt.submit')).isEmpty();
      // The turn is still the session's: found, and undone there too.
      final kept = container.read(chatMessagesProvider);
      check(
        hermesTranscriptUserRowIndex(
          transcript: [for (final row in _transcript) {...row}],
          messages: kept,
          index: 2,
        ),
      ).equals(4);
      check(await undoLastHermesTurn(container)).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1']);
    });

    // The older history a new chain replays has its own smaller budget;
    // the message being regenerated keeps what its send took.
    test('a regenerated message sends every image its send took', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) => switch (method) {
        'file.attach' => throw const _Refusal(4001, 'session not found'),
        'image.attach_bytes' => {
          'path': 'synthetic-${gateway.calls(method).length}.png',
          'mime': 'image/png',
        },
        'prompt.submit' => () {
          scheduleMicrotask(gateway.finishTurn);
          return null;
        }(),
        _ => null,
      };
      final service = _service(gateway, _Rest(_transcript));
      // Five images of 2 MB: more, and larger together, than the API server
      // takes in one message, within what a Desktop Gateway takes.
      String image(int i) =>
          'data:image/png;base64,'
          '${base64Encode(Uint8List(2 * 1024 * 1024)..[0] = i)}';
      final container = await _turnContainer(service, [
        ..._chat.take(2),
        _chat[2].copyWith(
          files: [
            for (var i = 0; i < 5; i++) {'type': 'image', 'url': image(i)},
          ],
        ),
        _chat[3],
      ], inputImages: true);

      await regenerateMessage(container, 'And drinks?', null);

      check(gateway.calls('image.attach_bytes')).length.equals(5);
      check(gateway.calls('prompt.submit').single['text'])
          .equals('And drinks?');
    });

    test('a held switch is asked with the session it holds, and is '
        'withdrawn when the send stops', () async {
      final gateway = _Gateway()
        ..handler = (method, params) =>
            method == 'config.set' && params['key'] == 'model'
            ? {'confirm_required': true}
            : null;
      final asked = Completer<HermesHeldModelSwitch>();
      final service = _service(
        gateway,
        _Rest(_transcript),
        confirmModelSwitch: (held) async {
          asked.complete(held);
          await held.stopped;
          return null;
        },
      );
      final container = await _turnContainer(service, _chat);

      final regenerating = regenerateMessage(container, 'And drinks?', null);
      final held = await asked.future;
      check(held.sessionId).equals('stored-1');
      check(held.stopped).isNotNull();
      await container.read(stopGenerationSettledProvider)();
      await regenerating;

      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('rewinds to the row it checked on the canonical wire', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway, _Rest(_transcript));

      check(await service.undoLastTurn('stored-1', rowId: 15)).isTrue();
      final rewind = gateway.calls('session.mutate').single;
      check(rewind['payload'] as Map).deepEquals({'target_message_id': 15});
      check(rewind['expected_revision']).equals(5);
    });

    // The row was checked before the fences were read: a turn stored in
    // between was rewound along with it.
    test('a turn stored after the row it checked refuses the undo', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway, _Rest(_transcript));

      await check(
        service.undoLastTurn('stored-1', rowId: 11),
      ).throws<StateError>();
      check(gateway.calls('session.mutate')).isEmpty();
    });

    test('a second undo while one runs does nothing', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, _chat);
      final held = rest.hold = Completer<void>();

      final first = undoLastHermesTurn(container);
      await _settle();
      check(await undoLastHermesTurn(container)).isFalse();
      held.complete();

      check(await first).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1']);
    });

    test('a message sent while the transcript is read stops the '
        'undo', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, _chat);
      final held = rest.hold = Completer<void>();

      final undo = undoLastHermesTurn(container);
      await _settle();
      container.read(chatMessagesProvider.notifier).setMessages([
        ..._chat,
        _message('u3', 'user', 'One more thing'),
      ]);
      held.complete();

      await check(undo).throws<StateError>();
      check(gateway.calls('session.undo')).isEmpty();
      check(container.read(chatMessagesProvider)).length.equals(5);
    });

    test('a turn Hermes did not drop stays in the chat', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) =>
          method == 'session.undo' ? {'removed': 0} : null;
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);

      await check(undoLastHermesTurn(container)).throws<StateError>();
      check(container.read(chatMessagesProvider)).length.equals(4);
    });

    // On the legacy wire Hermes refuses an undo when the turns it stored no
    // longer match the ones it holds, as when another process stored one.
    // Its refusal leaves the chat as it was.
    test('an undo Hermes refuses for a changed history leaves the chat',
        () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'session.undo') {
          throw const _Refusal(
            5008,
            'undo: session history changed before the rewind could be '
            'persisted',
          );
        }
        return null;
      };
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);

      await check(undoLastHermesTurn(container)).throws<Object>();
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1', 'u2', 'a2']);
    });

    // The legacy undo names no turn, and clients attached to one gateway
    // share its session: a turn another one finished after the chat read
    // the transcript was the one dropped.
    test('a turn stored before the legacy undo is sent refuses it', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, _chat);
      var reads = 0;
      rest.onRequest = (path) {
        if (path != '/api/sessions/stored-1/messages' || ++reads != 2) return;
        rest.transcript = [
          ..._transcript,
          {'id': 17, 'role': 'user', 'content': 'Sent from elsewhere'},
          {'id': 18, 'role': 'assistant', 'content': 'Noted.'},
        ];
      };

      await check(undoLastHermesTurn(container)).throws<StateError>();
      check(gateway.calls('session.undo')).isEmpty();
      check(container.read(chatMessagesProvider)).length.equals(4);
    });

    // A turn stored after that last read and dropped in its place: the
    // chat's own turn is still in the session, so it stays in the chat.
    test('a legacy undo that dropped another turn keeps the chat\'s', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) =>
          method == 'session.undo' ? {'removed': 2} : null;
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, _chat);

      await check(undoLastHermesTurn(container)).throws<StateError>();
      check(gateway.calls('session.undo')).length.equals(1);
      check(container.read(chatMessagesProvider)).length.equals(4);
    });

    // Reported as not undone, the turn would be undone again, and the one
    // before it dropped too.
    test('a legacy undo whose result cannot be read counts as done', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      final container = _chatContainer(service, _chat);
      var reads = 0;
      rest.onRequest = (path) {
        if (path == '/api/sessions/stored-1/messages' && ++reads == 3) {
          throw StateError('Hermes could not be reached.');
        }
      };

      check(await undoLastHermesTurn(container)).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1']);
    });

    test('a turn another app already undid leaves only the chat', () async {
      final gateway = _Gateway();
      final rest = _Rest(_transcript);
      final service = _service(gateway, rest);
      await service.getSessionMessages('stored-1');
      rest.transcript = _transcript.take(4).toList();
      final container = _chatContainer(service, _chat);

      check(await undoLastHermesTurn(container)).isTrue();

      // The session's last turn now is the first one: it stays.
      check(gateway.calls('session.undo')).isEmpty();
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1']);
    });

    test('a last turn the chat cannot match is not undone', () async {
      final gateway = _Gateway();
      final service = _service(gateway, _Rest(_transcript));
      final container = _chatContainer(service, [
        ..._chat.take(2),
        _message('u2', 'user', 'Not what the session holds'),
        _message('a2', 'assistant', 'Lemonade.'),
      ]);

      await check(undoLastHermesTurn(container)).throws<StateError>();
      check(gateway.calls('session.undo')).isEmpty();
      check(container.read(chatMessagesProvider)).length.equals(4);
    });
  });
  group('a turn sent from this chat', () {
    const fileRow = {
      'id': 17,
      'role': 'user',
      'content':
          'Bring the menu\n'
          '@file:/home/owl/.hermes/attachments/menu.txt\n\n'
          '--- Attached Context ---\n\n'
          'Synthetic menu: rolls, plums.',
    };
    const fileReceipt = {
      'row_ids': [17, 18],
      'complete': true,
      'user_row_id': 17,
      'final_assistant_row_id': 18,
    };
    ChatMessage placeholder() => _message('a3', 'assistant', '').copyWith(
      isStreaming: true,
      metadata: const {'transport': kHermesTransport},
    );
    final fileTurn = _message('u3', 'user', 'Bring the menu').copyWith(
      files: const [
        {'type': 'file', 'source': 'hermes_desktop_file', 'name': 'menu.txt'},
      ],
    );

    /// Sends [fileTurn] after [earlier]; Hermes stores it as [fileRow] and
    /// ends the turn with [receipt].
    Future<ProviderContainer> sendFileTurn(
      _Gateway gateway,
      _Rest rest, {
      List<ChatMessage>? earlier,
      Map<String, Object?> Function(Map<String, dynamic> submit)? receipt,
    }) async {
      gateway.handler = (method, params) {
        if (method != 'prompt.submit') return null;
        rest.transcript = [
          ...rest.transcript,
          fileRow,
          {'id': 18, 'role': 'assistant', 'content': 'Synthetic reply.'},
        ];
        scheduleMicrotask(
          () => gateway.finishTurn(
            receipt: receipt == null ? fileReceipt : receipt(params),
          ),
        );
        return null;
      };
      final history = earlier ?? _chat;
      final container = await _turnContainer(_service(gateway, rest), [
        ...history,
        fileTurn,
        placeholder(),
      ]);
      await dispatchHermesRunFromChatForTest(
        container,
        assistantMessageId: 'a3',
        input: 'Bring the menu',
        existingMessages: history,
      );
      return container;
    }

    Object? rowOf(ProviderContainer container, String id) => container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.id == id)
        .metadata?[kHermesRowIdMeta];

    // Hermes stored more than the words the chat shows: only the row its
    // receipt names says which turn this is, until the chat is read again.
    test('a prompt sent with a file is found by Branch and Undo without '
        'reading the chat again', () async {
      final gateway = _Gateway();
      final container = await sendFileTurn(gateway, _Rest(_transcript));

      final branch = await container
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: 'stored-1',
            title: 'Synthetic picnic',
            messages: container.read(chatMessagesProvider),
            index: 5,
          );
      check(branch).isNotNull();
      check(gateway.calls('session.branch').single['count']).equals(6);

      check(await undoLastHermesTurn(container)).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['u1', 'a1', 'u2', 'a2']);
    });

    // The regenerate cut row 15 and stored the prompt again, with the file
    // it references read anew: the row read before and its text are gone.
    test('a regenerated prompt is found at the row its receipt names',
        () async {
      const before =
          'Compare @file:notes.txt\n\n--- Attached Context ---\n\nOld notes.';
      const after =
          'Compare @file:notes.txt\n\n--- Attached Context ---\n\nNew notes.';
      final rest = _Rest([
        for (final row in _transcript)
          row['id'] == 15 ? {...row, 'content': before} : row,
      ]);
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method != 'prompt.submit') return null;
        rest.transcript = [
          ..._transcript.take(4),
          {'id': 17, 'role': 'user', 'content': after},
          {'id': 18, 'role': 'assistant', 'content': 'Synthetic reply.'},
        ];
        scheduleMicrotask(
          () => gateway.finishTurn(
            receipt: const {
              'row_ids': [17, 18],
              'complete': true,
              'user_row_id': 17,
              'final_assistant_row_id': 18,
            },
          ),
        );
        return null;
      };
      final container = await _turnContainer(_service(gateway, rest), [
        ..._chat.take(2),
        _message('u2', 'user', 'Compare @file:notes.txt').copyWith(
          metadata: const {
            kHermesRowIdMeta: 15,
            kHermesStoredPromptMeta: before,
          },
        ),
        _chat[3],
      ]);

      await regenerateMessage(container, 'Compare @file:notes.txt', null);

      check(
        gateway.calls('prompt.submit').single['truncate_before_row_id'],
      ).equals(15);
      final sent = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'u2');
      check(await undoLastHermesTurn(container)).isTrue();
      check(gateway.calls('session.undo')).length.equals(1);
      // The text row 15 stored names no row now.
      check(sent.metadata?.containsKey(kHermesStoredPromptMeta)).equals(false);
    });

    test('on the canonical wire, binds only the receipt of its own '
        'submission', () async {
      for (final (owner, bound) in [('ours', 17), ('another', null)]) {
        final gateway = _Gateway(authority: true);
        final container = await sendFileTurn(
          gateway,
          _Rest(_transcript),
          receipt: (submit) => {
            ...fileReceipt,
            'submission_id': owner == 'ours'
                ? submit['submission_id']
                : 'synthetic-other-submission',
          },
        );

        check(because: owner, rowOf(container, 'u3')).equals(bound);
      }
    });

    // Row ids only grow: a receipt naming one the chat already holds is
    // not this turn's.
    test('a receipt naming a row no newer than the chat knows binds '
        'nothing', () async {
      final gateway = _Gateway();
      final container = await sendFileTurn(
        gateway,
        _Rest(_transcript),
        earlier: [
          for (final (message, row) in [
            (_chat[0], 11),
            (_chat[1], 14),
            (_chat[2], 15),
            (_chat[3], 16),
          ])
            message.copyWith(metadata: {kHermesRowIdMeta: row}),
        ],
        receipt: (_) => {...fileReceipt, 'user_row_id': 16},
      );

      check(rowOf(container, 'u3')).isNull();
    });
  });

  group('Edit, as a window sends it', () {
    // The desktop's Edit is `turns.edit`, which runs the phone's own
    // resendEditedUserMessage in the chat's scope.
    test('cuts a Hermes chat before the edited turn and sends the new text '
        'in its place', () async {
      final gateway = _Gateway();
      gateway.handler = (method, params) {
        if (method == 'prompt.submit') scheduleMicrotask(gateway.finishTurn);
        return null;
      };
      final container = await _turnContainer(
        _service(gateway, _Rest(_transcript)),
        _chat,
      );

      final sent = await resendEditedUserMessage(
        container,
        messageId: 'u2',
        newText: 'And snacks?',
      );

      check(sent).isTrue();
      final submit = gateway.calls('prompt.submit').single;
      check(submit['text']).equals('And snacks?');
      check(submit['truncate_before_row_id']).equals(15);
      check(gateway.calls('session.undo')).isEmpty();
    });
  });
}
