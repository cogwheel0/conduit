part of 'hermes_desktop_canonical_test.dart';

/// Turns that begin in the open chat without a run here: queued here, or another
/// device's. The frames are those a gateway sends, in its order.
void _startedTurnCases(
  _Authority Function() gateway,
  HermesDesktopApiService Function() service,
) {
  late ProviderContainer app;
  late List<String> changed;
  var seq = 0;

  void open(
    ActiveConversationNotifier Function() chat, {
    List<Override> more = const [],
  }) {
    seq = 0;
    app = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service()),
        hermesConfigProvider.overrideWith(_SavedConfig.new),
        hermesActiveConnectionIdProvider.overrideWithValue('harbour'),
        activeConversationProvider.overrideWith(chat),
        selectedModelProvider.overrideWith(_HermesSelected.new),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        ...more,
      ],
    )..listen(chatMessagesProvider, (_, _) {});
    addTearDown(app.dispose);
    changed = [];
    final changes = service().transcriptChanges.listen(changed.add);
    addTearDown(changes.cancel);
  }

  void info(
    List<Map<String, Object?>> pending, {
    required bool running,
    String? admission,
  }) => gateway().event(
    'session.info',
    {'running': running, 'pending': pending},
    admission: admission,
    seq: ++seq,
  );
  void turn(String type, String admission, [Map<String, Object?> payload = const {}]) =>
      gateway().event(type, payload, admission: admission, seq: ++seq);

  List<(String, String, bool)> shown() => [
    for (final message in app.read(chatMessagesProvider))
      (message.role, message.content, message.isStreaming),
  ];
  Iterable<String> queued() =>
      service().queuedTurnsFor('local-1')!.map((turn) => turn.text);

  /// A turn of another device's runs, and [row] waits behind it.
  Future<void> waits(Map<String, Object?> row) async {
    info([
      _pendingRow('adm-0', 1, status: 'started'),
      row,
    ], running: true, admission: 'adm-0');
    await _settle();
    turn('message.complete', 'adm-0', {'text': 'Before.'});
    info([row], running: false, admission: 'adm-0');
    await _settle();
    changed.clear();
  }

  void ends(String admission, String input) {
    turn('message.complete', admission, {
      'text': 'At nine.',
      'status': 'complete',
      'persisted_turn': {
        'user_row_id': 27,
        'final_assistant_row_id': 28,
        'submission_id': input,
      },
    });
    info(const [], running: false, admission: admission);
  }

  for (final here in [true, false]) {
    test('${here ? 'queued here' : 'of another device'} is in the chat as it '
        'begins, and its answer streams', () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      var input = 'theirs';
      if (here) {
        await service().queue('local-1', 'When does the ferry go?');
        input = gateway().calls('prompt.submit').single['submission_id'] as String;
      }
      final submits = gateway().calls('prompt.submit').length;
      final row = _pendingRow(
        'adm-1',
        2,
        text: 'When does the ferry go?',
        inputId: input,
      );
      await waits(row);
      check(queued()).deepEquals(['When does the ferry go?']);
      check(shown()).isEmpty();

      turn('message.start', 'adm-1', {'turn_id': 't'});
      info(
        [{...row, 'status': 'started'}],
        running: true,
        admission: 'adm-1',
      );
      await _settle();
      check(shown()).deepEquals([
        ('user', 'When does the ferry go?', false),
        ('assistant', '', true),
      ]);
      check(queued()).isEmpty();
      final ids = [
        for (final message in app.read(chatMessagesProvider)) message.id,
      ];

      turn('message.delta', 'adm-1', {'text': 'At '});
      await _settle();
      app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
      check(shown().last).equals(('assistant', 'At ', true));
      turn('message.delta', 'adm-1', {'text': 'nine.'});
      ends('adm-1', input);
      await _settle();
      await pumpEventQueue();
      check(shown()).deepEquals([
        ('user', 'When does the ferry go?', false),
        ('assistant', 'At nine.', false),
      ]);
      check([
        for (final message in app.read(chatMessagesProvider)) message.id,
      ]).deepEquals(ids);
      check(
        app.read(chatMessagesProvider).first.metadata?[kHermesRowIdMeta],
      ).equals(27);
      check(
        app.read(chatMessagesProvider.notifier).wasAskedHere(ids.last),
      ).equals(here);
      // What another device sent along is told by the stored chat alone.
      check(changed).deepEquals([if (!here) 'local-1']);
      // It runs: nothing is sent for it.
      check(gateway().calls('prompt.submit')).length.equals(submits);
      check(gateway().calls('config.set')).isEmpty();
    });
  }

  for (final (how, ends) in [
    ('is left before the next word', false),
    ('had failed before it was joined', true),
  ]) {
    test('that $how is told nothing more', () async {
      open(_OtherChat.new);
      await service().readQueue('local-1');
      final started = <HermesStartedTurn>[];
      final turns = service().startedTurns.listen(started.add);
      addTearDown(turns.cancel);
      await waits(_pendingRow('adm-1', 2, text: 'Which pier?', inputId: 'theirs'));
      turn('message.start', 'adm-1', {'turn_id': 't'});
      if (ends) {
        turn('error', 'adm-1', {'message': 'No model answers.'});
      }
      await _settle();
      final events = started.single.events;
      check(events.open).isTrue();

      final left = CancelToken();
      final response = await service().followTurn(
        started.single,
        cancelToken: left,
      );
      final told = <HermesRunEvent>[];
      final done = response.events.listen(told.add).asFuture<void>();
      await _settle();
      if (!ends) left.cancel();
      await done;
      final before = told.length;

      // Nobody listens any more: a word must not end what else hears of it.
      turn('message.delta', 'adm-1', {'text': 'Pier '});
      await _settle();
      check(told).length.equals(before);
      check(events.open).isFalse();
    });
  }

  // Words can come at each step while this device joins the turn: each is there
  // once, and in its place. One that was on its way as it joined was lost.
  for (var step = 0; step < 16; step++) {
    test('has the words that come $step steps after it began', () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      final row = _pendingRow('adm-1', 2, text: 'Which pier?', inputId: 'theirs');
      await waits(row);
      turn('message.start', 'adm-1', {'turn_id': 't'});
      for (var i = 0; i < step; i++) {
        await null;
      }
      turn('message.delta', 'adm-1', {'text': 'Pier '});
      turn('message.delta', 'adm-1', {'text': 'two, '});
      await null;
      turn('message.delta', 'adm-1', {'text': 'at '});
      await _settle();
      turn('message.delta', 'adm-1', {'text': 'nine.'});
      await _settle();
      app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
      check(shown().last).equals(('assistant', 'Pier two, at nine.', true));
    });
  }

  for (final here in [true, false]) {
    test('${here ? 'queued here' : 'of another device'} in a chat that was left since '
        '${here ? 'tells what it waits for, and goes on as the chat is opened again' : 'tells nothing'}',
        () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      var input = 'theirs';
      if (here) {
        await service().queue('local-1', 'When does the ferry go?');
        input = gateway().calls('prompt.submit').single['submission_id'] as String;
      }
      final row = _pendingRow(
        'adm-1',
        2,
        text: 'When does the ferry go?',
        inputId: input,
      );
      await waits(row);
      final chat = app.read(activeConversationProvider)!;
      final other = markNativeHermesConversation(
        chat.copyWith(
          id: 'local:hermes_other-1',
          metadata: const {'hermesSessionId': 'other-1'},
        ),
      );
      app.read(activeConversationProvider.notifier).set(other);
      await _settle();
      final told = <WaitingPromptChange>[];
      final changes = app.read(waitingPromptChangesProvider).stream.listen(told.add);
      addTearDown(changes.cancel);

      turn('message.start', 'adm-1');
      info([{...row, 'status': 'started'}], running: true, admission: 'adm-1');
      turn('message.delta', 'adm-1', {'text': 'At '});
      turn('approval.request', 'adm-1', {
        'kind': 'approval',
        'prompt_id': 'prompt-a',
        'execution_generation': 2,
        'command': 'cat ferries.txt',
      });
      await _settle();
      await pumpEventQueue();
      check([
        for (final it in told.whereType<WaitingPromptOpened>())
          (it.scope, it.chatId),
      ]).deepEquals([
        if (here) (NotificationScope.hermes('harbour'), 'local-1'),
      ]);
      check(shown()).isEmpty();
      if (!here) return;

      // As Hermes has it by then. The same was asked before.
      ChatMessage stored(int row, String role, String content) => ChatMessage(
        id: 'row-$row',
        role: role,
        content: content,
        timestamp: DateTime.utc(2030),
        metadata: {kHermesRowIdMeta: row},
      );
      const before = [
        ('user', 'When does the ferry go?', false),
        ('assistant', 'Before.', false),
      ];
      app.read(activeConversationProvider.notifier).set(
        markNativeHermesConversation(
          chat.copyWith(
            messages: [
              stored(25, 'user', 'When does the ferry go?'),
              stored(26, 'assistant', 'Before.'),
              stored(27, 'user', 'When does the ferry go?'),
            ],
          ),
        ),
      );
      await _settle();
      check(shown()).deepEquals([
        ...before,
        ('user', 'When does the ferry go?', false),
        ('assistant', 'At ', true),
      ]);
      check(
        pendingHermesApprovalOf(app, app.read(chatMessagesProvider).last)?.approvalId,
      ).equals('prompt-a');
      turn('approval.settled', 'adm-1', {'prompt_id': 'prompt-a', 'choice': 'once'});
      turn('message.delta', 'adm-1', {'text': 'nine.'});
      ends('adm-1', input);
      await _settle();
      await pumpEventQueue();
      check(shown()).deepEquals([
        ...before,
        ('user', 'When does the ferry go?', false),
        ('assistant', 'At nine.', false),
      ]);
      check(gateway().calls('prompt.cancel')).isEmpty();
      check(gateway().calls('session.interrupt')).isEmpty();
    });
  }

  for (final (hears, says) in <(String, Object? Function()?)>[
    ('refuses the Stop', () => throw const _Refusal(-32000, 'busy')),
    (
      'is out of reach',
      () {
        scheduleMicrotask(
          () => gateway().incoming.addError(StateError('dropped')),
        );
        return _Authority.silent;
      },
    ),
    ('stops', null),
  ]) {
    test('sent from here ends at the press, and says '
        '${says == null ? 'nothing' : 'that its end is not known'} where Hermes '
        '$hears', () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      durableSend(app, 'When does the ferry go?', null).ignore();
      await _settle();
      await pumpEventQueue();
      turn('message.start', 'adm-1');
      turn('message.delta', 'adm-1', {'text': 'At '});
      await _settle();
      if (says != null) {
        gateway().handler = (method, params) => method == 'prompt.cancel'
            ? says()
            : gateway().defaults(method, params);
      }
      await app.read(stopGenerationSettledProvider)();
      check(shown().last).equals(('assistant', 'At ', false));
      await _settle();
      await pumpEventQueue();
      check(gateway().calls('prompt.cancel')).isNotEmpty();
      check(app.read(chatMessagesProvider).last.error?.turnMayHaveRun ?? false)
          .equals(says != null);
      check(app.read(hermesStopsRefusedProvider)).equals(0);
    });
  }

  test('that began by itself is stopped by Stop', () async {
    open(_NativeHermesChat.new);
    await service().readQueue('local-1');
    await waits(_pendingRow('adm-1', 2, text: 'When does the ferry go?'));
    turn('message.start', 'adm-1');
    turn('message.delta', 'adm-1', {'text': 'At '});
    await _settle();
    await app.read(stopGenerationSettledProvider)();
    await _settle();
    check(gateway().calls('prompt.cancel').single['admission_id'])
        .equals('adm-1');
    check(shown().last).equals(('assistant', 'At ', false));
  });

  // Something else began it before the chat was opened: there is no run of it here.
  for (final (what, stored) in [
    ('before its first words', const <ChatMessage>[]),
    (
      'with words so far',
      [
        ChatMessage(
          id: 'step',
          role: 'assistant',
          content: 'I will look.',
          timestamp: DateTime.utc(2030),
        ),
      ],
    ),
  ]) {
    test('that ran as the chat was opened is stopped by Stop, $what', () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      app
          .read(chatMessagesProvider.notifier)
          .setMessages(
            restoreHermesDesktopRunningMessage(
              stored,
              sessionId: 'local-1',
              modelId: 'hermes',
              isRunning: true,
            ),
          );
      // Hermes refuses the first: the turn goes on there.
      gateway().handler = (method, params) => method == 'session.interrupt'
          ? throw const _Refusal(4001, 'refused')
          : gateway().defaults(method, params);
      check(await app.read(stopGenerationSettledProvider)()).isFalse();
      await _settle();
      check(shown().last.$3).isTrue();
      check(app.read(hermesStopsRefusedProvider)).equals(1);

      gateway().handler = null;
      check(await app.read(stopGenerationSettledProvider)()).isTrue();
      await _settle();
      check(gateway().calls('session.interrupt')).length.equals(2);
      check(shown().last.$3).isFalse();
      check(app.read(hermesStopsRefusedProvider)).equals(1);
    });
  }

  // It can be another device's, and goes on at Hermes without us.
  for (final (what, ends) in <(String, void Function(HermesRunRegistry))>[
    ('signing out or another server', (runs) => runs.cancelAll()),
    ('quitting', (_) => app.dispose()),
  ]) {
    test('is not stopped by $what', () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      await waits(_pendingRow('adm-1', 2, text: 'When does the ferry go?'));
      turn('message.start', 'adm-1');
      turn('message.delta', 'adm-1', {'text': 'At '});
      await _settle();
      check(shown().last.$3).isTrue();

      ends(app.read(hermesRunRegistryProvider));
      await _settle();
      await pumpEventQueue();
      check(gateway().calls('prompt.cancel')).isEmpty();
      check(gateway().calls('session.interrupt')).isEmpty();
    });
  }

  // The first is still getting ready as the second begins.
  test('stays in the open chat as the one before it is settled', () async {
    final watched = Completer<void>();
    var asked = 0;
    open(
      _NativeHermesChat.new,
      more: [
        pushHermesSessionWatchProvider.overrideWithValue(
          (_, _) => asked++ == 0 ? watched.future : Future.value(),
        ),
      ],
    );
    await service().readQueue('local-1');
    final last = _pendingRow('adm-2', 3, text: 'And back?');
    await waits(_pendingRow('adm-1', 2, text: 'When does the ferry go?'));
    info([_pendingRow('adm-1', 2, text: 'When does the ferry go?'), last],
        running: false);
    turn('message.start', 'adm-1');
    turn('message.complete', 'adm-1', {'text': 'At nine.'});
    info([last], running: false, admission: 'adm-1');
    turn('message.start', 'adm-2');
    await _settle();
    watched.complete();
    await _settle();
    await pumpEventQueue();
    const questions = ['When does the ferry go?', 'And back?'];
    List<String> asks(List<ChatMessage> messages) => [
      for (final message in messages)
        if (message.role == 'user') message.content,
    ];
    check(asks(app.read(chatMessagesProvider))).deepEquals(questions);
    check(asks(app.read(activeConversationProvider)!.messages))
        .deepEquals(questions);
  });

  // Hermes can end it before the push hears that this chat is watched.
  test('counts on the push only for a watch that was there as it began',
      () async {
    final watches = HermesPushWatches();
    open(
      _NativeHermesChat.new,
      more: [
        hermesPushWatchesProvider.overrideWithValue(watches),
        pushHermesSessionWatchProvider.overrideWithValue((
          connection,
          session,
        ) async {
          watches.record(connection, session, ttl: const Duration(days: 1));
        }),
      ],
    );
    final leftToPush = <(String, bool)>[];
    final ends = app
        .read(hermesRunRegistryProvider)
        .completions
        .listen(
          (end) => leftToPush.add((
            end.message.content,
            watches.watchedForTurn(end.connectionId, end.sessionId),
          )),
        );
    addTearDown(ends.cancel);
    await service().readQueue('local-1');
    for (final (admission, answer) in [('adm-1', 'At nine.'), ('adm-2', 'At ten.')]) {
      await waits(_pendingRow(admission, 2, text: 'When?'));
      turn('message.start', admission);
      turn('message.complete', admission, {'text': answer});
      info(const [], running: false, admission: admission);
      await _settle();
      await pumpEventQueue();
    }
    check(watches.isWatched('harbour', 'local-1')).isTrue();
    check(leftToPush).deepEquals([('At nine.', false), ('At ten.', true)]);
  });

  test('that waited follows another that did', () async {
    open(_NativeHermesChat.new);
    await service().readQueue('local-1');
    final last = _pendingRow('adm-2', 3, text: 'And back?');
    await waits(_pendingRow('adm-1', 2, text: 'When does the ferry go?'));
    info([_pendingRow('adm-1', 2, text: 'When does the ferry go?'), last],
        running: false);
    turn('message.start', 'adm-1');
    turn('message.delta', 'adm-1', {'text': 'At nine.'});
    turn('message.complete', 'adm-1', {'text': 'At nine.'});
    info([last], running: false, admission: 'adm-1');
    turn('message.start', 'adm-2');
    turn('message.delta', 'adm-2', {'text': 'At ten.'});
    turn('message.complete', 'adm-2', {'text': 'At ten.'});
    info(const [], running: false, admission: 'adm-2');
    await _settle();
    await pumpEventQueue();
    check(shown()).deepEquals([
      ('user', 'When does the ferry go?', false),
      ('assistant', 'At nine.', false),
      ('user', 'And back?', false),
      ('assistant', 'At ten.', false),
    ]);
  });

  for (final (what, sent, settled) in [
    ('sent from here, is over', true, true),
    ('sent from here, is still told', true, false),
    ('that waited, too, is still told', false, false),
  ]) {
    test('that waited has none of the words of the one before it: that, $what',
        () async {
      open(_NativeHermesChat.new);
      await service().readQueue('local-1');
      final last = _pendingRow('adm-2', 3, text: 'And back?');
      if (sent) {
        durableSend(app, 'When does the ferry go?', null).ignore();
        await _settle();
        await pumpEventQueue();
        check(gateway().calls('prompt.submit')).length.equals(1);
        turn('message.start', 'adm-1');
        info([last], running: true, admission: 'adm-1');
      } else {
        final first = _pendingRow('adm-1', 2, text: 'When does the ferry go?');
        await waits(first);
        info([first, last], running: false);
        turn('message.start', 'adm-1');
      }
      turn('message.delta', 'adm-1', {'text': 'At '});
      await _settle();
      turn('message.delta', 'adm-1', {'text': 'nine.'});
      if (settled) {
        turn('message.complete', 'adm-1', {'text': 'At nine.'});
        info([last], running: false, admission: 'adm-1');
      }
      turn('message.start', 'adm-2');
      await _settle();
      turn('message.delta', 'adm-2', {'text': 'At '});
      await _settle();
      Iterable<String> words() {
        app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
        return shown().map((message) => message.$2);
      }

      check(words()).deepEquals([
        'When does the ferry go?',
        'At nine.',
        'And back?',
        'At ',
      ]);
      turn('message.delta', 'adm-2', {'text': 'ten.'});
      turn('message.complete', 'adm-2', {'text': 'At ten.'});
      info(const [], running: false, admission: 'adm-2');
      await _settle();
      await pumpEventQueue();
      check(words().last).equals('At ten.');
      check(shown().last.$3).isFalse();
    });
  }

  /// adm-1 begins, and the socket goes in the same moment: what follows it has to read
  /// the session first, which [resumes] answers.
  Future<void> beginsAsTheSocketGoes(
    Object? Function(Map<String, dynamic> params) resumes,
  ) async {
    await service().readQueue('local-1');
    await waits(_pendingRow('adm-1', 2, text: 'When does the ferry go?'));
    gateway().handler = (method, params) => method == 'session.resume'
        ? resumes(params)
        : gateway().defaults(method, params);
    turn('message.start', 'adm-1');
    gateway().incoming.addError(StateError('gone'));
    await _settle();
  }

  /// Hermes answers what [beginsAsTheSocketGoes] left silent, and all that comes.
  /// Each is answered by itself, the [last] first or as they were asked.
  Future<void> answersReads({bool last = false}) async {
    gateway().handler = null;
    final reads = [
      for (final frame in gateway().sent)
        if (frame['method'] == 'session.resume') frame['id'],
    ];
    for (final id in last ? reads.reversed : reads) {
      gateway().incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': gateway().snapshot('local-1'),
        }),
      );
      await _settle();
    }
  }

  test('that this device cannot follow is not offered to be sent again',
      () async {
    open(_NativeHermesChat.new);
    await beginsAsTheSocketGoes(
      (_) => throw const _Refusal(-32000, 'storage_unavailable'),
    );
    await pumpEventQueue();
    final answer = app.read(chatMessagesProvider).last;
    check(answer.isStreaming).isFalse();
    check(answer.error).isNotNull().has((error) => error.turnMayHaveRun, 'may have run').isTrue();
  });

  test('is stopped at Hermes by a Stop before this device follows it',
      () async {
    open(_NativeHermesChat.new);
    await beginsAsTheSocketGoes((_) => _Authority.silent);
    check(shown().last.$3).isTrue();
    unawaited(app.read(stopGenerationSettledProvider)());
    await _settle();
    await answersReads();
    await _settle();
    await pumpEventQueue();
    check(gateway().calls('prompt.cancel').map((call) => call['admission_id']))
        .deepEquals(['adm-1']);
  });

  for (final first in [true, false]) {
    test('and the next are both whole when this device follows '
      '${first ? 'the first' : 'both'} only after they ended'
      '${first ? '' : ', the next before the first'}', () async {
    open(_NativeHermesChat.new);
    await beginsAsTheSocketGoes((_) => _Authority.silent);
    final last = _pendingRow('adm-2', 3, text: 'And back?');
    info([last], running: true, admission: 'adm-1');
    turn('message.complete', 'adm-1', {'text': 'At nine.'});
    info([last], running: false, admission: 'adm-1');
    turn('message.start', 'adm-2');
    turn('message.delta', 'adm-2', {'text': 'At ten.'});
    turn('message.complete', 'adm-2', {'text': 'At ten.'});
    info(const [], running: false, admission: 'adm-2');
    await _settle();
    check([for (final (_, _, streams) in shown()) streams])
        .deepEquals([false, true, false, true]);

    await answersReads(last: !first);
    await pumpEventQueue();
    check(shown()).deepEquals([
      ('user', 'When does the ferry go?', false),
      ('assistant', 'At nine.', false),
      ('user', 'And back?', false),
      ('assistant', 'At ten.', false),
    ]);
    });
  }

  for (final (what, chat, more) in <
    (String, ActiveConversationNotifier Function(), Map<String, Object?>)
  >[
    ('of an automation', _NativeHermesChat.new, {'automation': true}),
    ('that is hidden', _NativeHermesChat.new, {'display_kind': 'hidden'}),
    ('of a chat that is not open', _OtherChat.new, const {}),
  ]) {
    test('$what: adds nothing to the open chat, and is read at its end',
        () async {
      open(chat);
      await service().readQueue('local-1');
      await waits({..._pendingRow('adm-1', 2, text: 'Wake up.'), ...more});
      // Its words are a question only where a chat shows one.
      void saysWords() => check(service().runningTurnFor('local-1')?.text ?? '')
          .equals(more.isEmpty ? 'Wake up.' : '');
      turn('message.start', 'adm-1');
      turn('message.delta', 'adm-1', {'text': 'Done.'});
      await _settle();
      saysWords();
      info([
        {
          ..._pendingRow('adm-1', 2, status: 'started', text: 'Wake up.'),
          ...more,
        },
      ], running: true, admission: 'adm-1');
      await _settle();
      saysWords();
      check(shown()).isEmpty();
      ends('adm-1', 'sub-adm-1');
      await _settle();
      check(shown()).isEmpty();
      check(changed).contains('local-1');
    });
  }
}

final class _SavedConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    connectionId: 'harbour',
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}

final class _HermesSelected extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel();
}

final class _OtherChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_local-9',
      title: 'Gardens',
      createdAt: DateTime.utc(2030),
      updatedAt: DateTime.utc(2030),
      metadata: const {'hermesSessionId': 'local-9'},
    ),
  );
}
