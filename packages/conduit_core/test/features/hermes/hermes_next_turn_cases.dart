part of 'hermes_desktop_canonical_test.dart';

/// A chat opened while a turn runs in it already, which no run here follows: the
/// message that waits behind it shows as its own turn begins, and its answer streams.
void _nextTurnCases() {
  late _Authority gateway;
  late HermesDesktopApiService service;
  late List<Map<String, Object?>> rows;
  late List<Map<String, String>> reads;
  late ProviderContainer app;
  late bool unread;
  var seq = 0;

  Map<String, Object?> stored(int id, String role, String content) => {
    'id': id,
    'role': role,
    'content': content,
  };
  void event(
    String type,
    String admission, [
    Map<String, Object?> payload = const {},
  ]) => gateway.event(type, payload, admission: admission, seq: ++seq);
  void info(
    String admission,
    List<Map<String, Object?>> pending, {
    required bool running,
  }) => event('session.info', admission, {'running': running, 'pending': pending});

  /// The chat as it is on the screen, `~` for an answer that is written.
  List<String> shown() {
    app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
    return [
      for (final message in app.read(chatMessagesProvider))
        '${message.role == 'user' ? '> ' : ''}${message.content}'
            '${message.isStreaming ? '~' : ''}',
    ];
  }

  /// The chat as the phone reads it, while its session runs or not.
  Future<List<ChatMessage>> reading() async {
    final page = await service.getSessionMessagesPage('local-1');
    final waiting = await service.pendingDecisionsForSession('local-1');
    return restoreHermesDesktopRunningMessage(
      hermesMessagesToChatMessages(page.messages, modelId: 'hermes')
        ..addAll(hermesPendingDesktopDecisionMessages(waiting, modelId: 'hermes')),
      sessionId: 'local-1',
      modelId: 'hermes',
      isRunning:
          service.turnStateFor('local-1') == HermesDesktopTurnState.running,
    );
  }

  setUp(() {
    seq = 0;
    unread = false;
    rows = [
      stored(1, 'user', 'Which boats are in?'),
      stored(2, 'assistant', 'All but one.'),
      stored(3, 'user', 'When does the ferry go?'),
    ];
    reads = [];
    gateway = _Authority();
    final serves = _newestFirst(rows, reads).routes;
    service = _service(
      gateway,
      rest: _Rest({
        for (final MapEntry(:key, :value) in serves.entries)
          key: (request) => unread ? (503, const {}) : value(request),
      }),
    );
    app = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service),
        hermesConfigProvider.overrideWith(_SavedConfig.new),
        hermesActiveConnectionIdProvider.overrideWithValue('harbour'),
        activeConversationProvider.overrideWith(_NativeHermesChat.new),
        selectedModelProvider.overrideWith(_HermesSelected.new),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
      ],
    )..listen(chatMessagesProvider, (_, _) {});
    addTearDown(app.dispose);
  });

  /// adm-1 runs as the chat is opened, and [text] waits behind it. Answers what the
  /// gateway calls that one.
  Future<String> opened(String text, {required bool here}) async {
    gateway.handler = (method, params) => switch (gateway.defaults(method, params)) {
      final Map<String, Object?> snapshot when method == 'session.resume' => {
        ...snapshot,
        'running': true,
        'pending': [_pendingRow('adm-1', 1, status: 'started')],
      },
      final answer => answer,
    };
    app.read(chatMessagesProvider.notifier).setMessages(await reading());
    var input = 'theirs';
    if (here) {
      await service.queue('local-1', text);
      input = gateway.calls('prompt.submit').single['submission_id'] as String;
    }
    info('adm-1', [
      _pendingRow('adm-1', 1, status: 'started'),
      _pendingRow('adm-2', 2, text: text, inputId: input),
    ], running: true);
    await _settle();
    return input;
  }

  /// adm-1 ends, and adm-2 begins at once.
  void turns(String text, String input) {
    gateway.handler = null;
    rows.add(stored(5, 'assistant', 'At nine.'));
    event('message.complete', 'adm-1', {'text': 'At nine.'});
    final next = _pendingRow('adm-2', 2, text: text, inputId: input);
    info('adm-1', [next], running: false);
    rows.add(stored(6, 'user', text));
    event('message.start', 'adm-2');
    info('adm-2', [
      {...next, 'status': 'started'},
    ], running: true);
  }

  for (final here in [true, false]) {
    for (final (words, before) in [
      ('nothing', const <String>[]),
      ('its first step', const ['I will look.']),
    ]) {
      test('a message ${here ? 'queued here' : 'of another device'} streams after a '
          'turn that ran as the chat was opened, with $words of it there', () async {
        for (final step in before) {
          rows.add(stored(4, 'assistant', step));
        }
        final input = await opened('And back?', here: here);
        check(shown()).deepEquals([
          '> Which boats are in?',
          'All but one.',
          '> When does the ferry go?',
          if (before.isEmpty) '~' else 'I will look.~',
        ]);
        turns('And back?', input);
        await _settle();
        await pumpEventQueue();
        final asked = [
          '> Which boats are in?',
          'All but one.',
          '> When does the ferry go?',
          ...before,
          'At nine.',
          '> And back?',
        ];
        check(shown()).deepEquals([...asked, '~']);
        event('message.delta', 'adm-2', {'text': 'At '});
        await _settle();
        check(shown()).deepEquals([...asked, 'At ~']);
        event('message.delta', 'adm-2', {'text': 'ten.'});
        event('message.complete', 'adm-2', {'text': 'At ten.'});
        info('adm-2', const [], running: false);
        await _settle();
        await pumpEventQueue();
        check(shown()).deepEquals([...asked, 'At ten.']);
      });
    }
  }

  test('may say the same as the one before it', () async {
    const same = 'When does the ferry go?';
    final input = await opened(same, here: true);
    turns(same, input);
    event('message.delta', 'adm-2', {'text': 'At ten'});
    await _settle();
    await pumpEventQueue();
    check(shown().skip(2)).deepEquals([
      '> $same',
      'At nine.',
      '> $same',
      'At ten~',
    ]);
  });

  test('keeps the words so far of the turn before it where the chat cannot be read',
      () async {
    rows.add(stored(4, 'assistant', 'I will look.'));
    final input = await opened('And back?', here: true);
    unread = true;
    turns('And back?', input);
    event('message.delta', 'adm-2', {'text': 'At ten'});
    await _settle();
    await pumpEventQueue();
    check(shown().skip(3)).deepEquals(['I will look.', '> And back?', 'At ten~']);
  });

  test('is there once where the chat was read just before', () async {
    final input = await opened('And back?', here: true);
    // The page reads the chat at the end of the first: it has the next one by then.
    rows.addAll([
      stored(5, 'assistant', 'At nine.'),
      stored(6, 'user', 'And back?'),
    ]);
    final read = await reading();
    rows.removeRange(rows.length - 2, rows.length);
    app.read(chatMessagesProvider.notifier).setMessages(read);
    check(shown().skip(3)).deepEquals(['At nine.', '> And back?', '~']);
    turns('And back?', input);
    event('message.delta', 'adm-2', {'text': 'At ten'});
    await _settle();
    await pumpEventQueue();
    check(shown().skip(3)).deepEquals(['At nine.', '> And back?', 'At ten~']);
  });
}
