part of 'chat_page_answer_end_test.dart';

/// Turns that Hermes begins by itself in the open chat: a message queued on this device
/// goes to the top as a sent one does, another device's leaves the page where it is.
void _hermesBegins() {
  ChatMessage said(String id, String role, String content) => ChatMessage(
    id: id,
    role: role,
    content: content,
    timestamp: DateTime.utc(2026, 7, 13),
  );
  final messages = [
    said('q', 'user', 'markAskedx tides?'),
    said('a', 'assistant', '${_answer(20)}\n\nmarkEndx'),
  ];
  const next = 'markLaterx and tomorrow?';
  Finder toLatest() => find.bySemanticsLabel(_toLatest).hitTestable();

  for (final (what, here, scrolled) in [
    ('queued on this device goes to the top', true, false),
    ('of another device leaves the page where it is', false, false),
    ('queued here leaves a reader further up where they are', true, true),
  ]) {
    testWidgets('a waiting Hermes message $what', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway();
      final (:app, :close) = await _open(
        tester,
        realCore: true,
        model: hermesSyntheticModel(),
        more: [
          hermesApiServiceProvider.overrideWithValue(gateway.service),
          hermesConfigProvider.overrideWith(_GatewayConfig.new),
        ],
      );
      try {
        app
            .read(activeConversationProvider.notifier)
            .set(
              markNativeHermesConversation(
                Conversation(
                  id: 'local:hermes_tides',
                  title: 'Tides',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  messages: messages,
                  metadata: const {'hermesSessionId': 'tides'},
                ),
              ),
            );
        await _settle(tester);
        await gateway.service.readQueue('tides');
        await _settle(tester);
        // The text comes down with the composer as the waiting row there goes.
        if (scrolled) {
          await tester.drag(
            find.byType(ChatTimelineViewport),
            const Offset(0, 500),
          );
          await _settle(tester);
        }
        final before = _lines(tester);
        check(before).isNotEmpty();
        if (!scrolled) check(before).containsKey('markEndx');

        var input = 'theirs';
        if (here) {
          unawaited(gateway.service.queue('tides', next));
          await _settle(tester);
          input = gateway.queued!;
        }
        gateway.info(input, 'queued', running: false);
        await _settle(tester);
        gateway
          ..event('message.start', const {})
          ..info(input, 'started', running: true)
          ..event('message.delta', {'text': _answer(9)});
        await _settle(tester);

        void inPlace(String when) {
          final now = _lines(tester);
          if (here && !scrolled) {
            check(because: when, now['markLaterx']).isNotNull().isLessThan(200);
            check(because: when, now).not((it) => it.containsKey('markEndx'));
          } else {
            check(because: when, {
              for (final line in before.keys) line: now[line],
            }).deepEquals(before);
            check(because: when, toLatest().evaluate()).isNotEmpty();
          }
        }

        check(app.read(chatMessagesProvider)).length.equals(4);
        inPlace('while it is written');
        final asked = _lines(tester)['markLaterx'];

        gateway
          ..event('message.complete', {'text': _answer(9)})
          ..event('session.info', const {
            'running': false,
            'pending': <Object?>[],
          });
        await _settle(tester);
        check(app.read(chatMessagesProvider).last)
          ..has((it) => it.isStreaming, 'is streaming').isFalse()
          ..has((it) => it.content, 'words').equals(_answer(9));
        inPlace('at its end');
        check(_lines(tester)['markLaterx']).equals(asked);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }
}

final _gatewayConfig = HermesConfig(
  enabled: true,
  connectionId: 'harbour',
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.legacyToken,
  desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
);

final class _GatewayConfig extends HermesConfigController {
  @override
  HermesConfig build() => _gatewayConfig;
}

/// A Desktop Gateway with a session authority and one session, `tides`.
final class _Gateway implements WebSocketChannel, WebSocketSink {
  late final service = HermesDesktopApiService(
    config: _gatewayConfig,
    dio: Dio()..httpClientAdapter = _GatewayStatus(),
    rpc: HermesDesktopRpcClient(channelFactory: (_, _, {httpClient}) => this),
  );
  final _frames = StreamController<dynamic>.broadcast();
  var _seq = 0;

  /// The submission id of the message queued here.
  String? queued;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<dynamic> get stream {
    scheduleMicrotask(
      () => _send('gateway.ready', {'session_authority': true}),
    );
    return _frames.stream;
  }

  @override
  WebSocketSink get sink => this;

  void _send(
    String type,
    Object payload, [
    Map<String, Object?> more = const {},
  ]) => _frames.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {'type': type, 'payload': payload, ...more},
    }),
  );

  void event(String type, Map<String, Object?> payload) =>
      _send(type, payload, {
        'session_id': 'tides',
        'replay_epoch': 'epoch-1',
        'admission_id': 'adm-1',
        'seq': ++_seq,
      });

  void info(String input, String status, {required bool running}) =>
      event('session.info', {
        'running': running,
        'pending': [
          {
            'admission_id': 'adm-1',
            'sequence': 2,
            'status': status,
            'input_id': input,
            'text': 'markLaterx and tomorrow?',
            'controls': const <String>[],
            'steering': false,
          },
        ],
      });

  @override
  void add(dynamic data) {
    final {'id': Object id, 'method': String method} =
        jsonDecode(data as String) as Map;
    final params = (jsonDecode(data) as Map)['params'] as Map? ?? const {};
    if (method == 'prompt.submit') queued = params['submission_id'] as String?;
    final answer = switch (method) {
      'session.resume' => {
        'session_id': 'tides',
        'stored_session_id': 'tides',
        'messages': const <Object?>[],
        'message_count': 0,
        'running': false,
        'authority_epoch': 1,
        'replay_epoch': 'epoch-1',
        'last_sequence': 0,
        'subscription_id': 'sub-1',
        'revision': 3,
        'execution_generation': 2,
        'pending': const <Object?>[],
        'prompts': const <Object?>[],
        'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
      },
      'prompt.submit' => {'admission_id': 'adm-1', 'status': 'queued'},
      _ => const <String, Object?>{},
    };
    scheduleMicrotask(
      () => _frames.isClosed
          ? null
          : _frames.add(
              jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': answer}),
            ),
    );
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_closed) return;
    _closed = true;
    service.close();
    await _frames.close();
  }

  bool _closed = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Its `/api/status`, which asks for no sign-in.
final class _GatewayStatus implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final there = options.uri.path == '/api/status';
    return ResponseBody.fromString(
      jsonEncode({
        if (there) 'auth_required': false,
        if (there) 'gateway_running': true,
      }),
      there ? 200 : 404,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
