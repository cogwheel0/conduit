part of 'hermes_running_turn_test.dart';

/// An answer asked for here whose Stop Hermes refuses, or doesn't hear: it can go on there.
void _stoppedHereCases(
  ({
    FakeHermesGateway gateway,
    EventBus events,
    TurnsService turns,
    ChatsService chats,
    ProviderContainer core,
    HermesDesktopApiService Function() desktop,
    List<Map<String, Object?>> rows,
    List<EventEnvelope> told,
    StreamController<EventEnvelope> arrivals,
  }) Function() now, {
  /// What the gateway lists as running from now on.
  required void Function(List<Map<String, Object?>> pending) runs,
  required Future<EventEnvelope> Function(
    String name, [
    bool Function(Map<String, dynamic> payload)? where,
  ]) event,
  required Future<void> Function(String method, {bool answers}) asked,
  required Future<List<(String, String, bool)>> Function() shown,
  required Future<int> Function() asksNoMore,
  required Future<void> Function() open,
  required Future<void> Function(String words) says,
  required Map<String, Object?> Function(
    int seq,
    String type, [
    Map<String, Object?> payload,
  ]) numbered,
  required Map<String, Object?> Function(String admission, String text)
  startedRow,
  required Map<String, Object?> Function(int id, String role, String content) row,
}) {
  /// 'Ring the bells.', asked for here, as Hermes has said 'Bell 1 rings.' to it.
  Future<(ProviderContainer, void Function(int, String, [Map<String, Object?>]))>
  asksHere() async {
    final agent = Completer<String>();
    now().core.listen(modelsProvider, (_, next) {
      final model = next.value
          ?.where((model) => model.id.startsWith('hermes:agent:'))
          .firstOrNull;
      if (model != null && !agent.isCompleted) agent.complete(model.id);
    }, fireImmediately: true);
    var pending = <Map<String, Object?>>[];
    final gateway = now().gateway;
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    gateway.answers['prompt.submit'] = (params) {
      runs(pending = [
        {
          ...startedRow('adm-9', 'Ring the bells.'),
          'input_id': params['submission_id'],
        },
      ]);
      now().rows.add(row(13, 'user', 'Ring the bells.'));
      return {'admission_id': 'adm-9', 'status': 'started'};
    };
    final frames = <Map<String, Object?>>[];
    gateway.answers['session.events.since'] = (_) => {
      'epoch': 'epoch-1',
      'truncated': false,
      'events': [...frames],
    };
    void tells(int seq, String type, [Map<String, Object?> payload = const {}]) {
      frames.add({...numbered(seq, type, payload), 'admission_id': 'adm-9'});
      gateway.frame(frames.last);
    }

    await open();
    final scope = await now().turns.holdScope(_chat);
    addTearDown(() => now().turns.releaseScope(_chat));
    await now().turns.send(
      SendTurn(
        chatId: _chat,
        text: 'Ring the bells.',
        model: await agent.future,
      ),
    );
    await asksNoMore();
    tells(8, 'message.start');
    tells(9, 'session.info', {'running': true, 'pending': pending});
    tells(10, 'message.delta', {'text': 'Bell 1 rings.'});
    await says('Bell 1 rings.');

    return (scope, tells);
  }

  test('asked for here, it ends at the press where Hermes refuses the Stop, says that '
      'its end is not known, and goes on as Hermes runs it', () async {
    final (scope, tells) = await asksHere();
    final gateway = now().gateway;

    // Hermes takes a while to say no.
    final refused = Completer<Object?>();
    gateway.answers['prompt.cancel'] = (_) => refused.future;
    final asksToStop = asked('prompt.cancel', answers: true);
    await now().turns.stop(_chat);
    await event(ConduitEvents.turnFinished);
    ChatMessage last() => scope.read(chatMessagesProvider).last;
    await asksToStop;
    check(last())
      ..has((it) => it.isStreaming, 'streams').isFalse()
      ..has((it) => it.error, 'error').isNull();
    now().told.clear();
    refused.complete(const FakeRpcRefusal(5000, 'busy'));
    await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
    check((await now().chats.get(_chat))!.messages.last.blocks.map((it) => it.type))
        .contains('failure.hermesUnsure');
    check(last())
      ..has((it) => it.content, 'words').equals('Bell 1 rings.')
      ..has((it) => it.isStreaming, 'streams').isFalse()
      ..has((it) => it.error?.turnMayHaveRun, 'may have run').equals(true);

    now().told.clear();
    tells(11, 'message.delta', {'text': ' Bell 2 rings.'});
    tells(12, 'session.info', {
      'running': true,
      'pending': [startedRow('adm-9', 'Ring the bells.')],
    });
    await event(ConduitEvents.turnStarted);
    await says('Bell 1 rings. Bell 2 rings.');
    runs(const []);
    now().rows.add(row(14, 'assistant', 'Bell 1 rings. Bell 2 rings.'));
    tells(13, 'message.complete', {'text': 'Bell 1 rings. Bell 2 rings.'});
    tells(14, 'session.info', {'running': false, 'pending': <Object?>[]});
    await event(ConduitEvents.turnFinished);
    await asksNoMore();
    check((await shown()).skip(2)).deepEquals([
      ('user', 'Ring the bells.', false),
      ('assistant', 'Bell 1 rings. Bell 2 rings.', false),
    ]);
    check(last().error).isNull();
  });

  test('asked for here, the refusal of its Stop is told, also once another answer was '
      'stopped after it', () async {
    final (scope, _) = await asksHere();
    final gateway = now().gateway;
    final refused = Completer<Object?>();
    gateway.answers['prompt.cancel'] = (params) =>
        params['admission_id'] == 'adm-9' ? refused.future : {'status': 'cancelled'};
    final first = scope.read(chatMessagesProvider).last.id;
    await now().turns.stop(_chat);
    gateway.answers['prompt.submit'] = (params) =>
        {'admission_id': 'adm-10', 'status': 'started'};
    final submitted = asked('prompt.submit', answers: true);
    await now().turns.send(const SendTurn(chatId: _chat, text: 'And the gong?'));
    await submitted;
    now().told.clear();
    await now().turns.stop(_chat);
    await event(ConduitEvents.turnFinished);
    await now().turns.settled(_chat);
    await now().desktop().pendingDecisionsForSession('another');
    now().told.clear();

    refused.complete(const FakeRpcRefusal(5000, 'busy'));
    await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
    final shown = (await now().chats.get(_chat))!.messages;
    check(shown.singleWhere((it) => it.id == first).blocks.map((it) => it.type))
        .contains('failure.hermesUnsure');
  });

  test('asked for here, stopped without a word from Hermes, it is there whole as '
      'that is known, though the turn was over before', () async {
    final (scope, tells) = await asksHere();
    final answered = Completer<Object?>();
    now().gateway.answers['prompt.cancel'] = (_) => answered.future;
    await now().turns.stop(_chat);
    ChatMessage last() => scope.read(chatMessagesProvider).last;
    runs(const []);
    now().rows.add(row(14, 'assistant', 'Bell 1 rings. Bell 2 rings.'));
    tells(11, 'session.info', {'running': false, 'pending': <Object?>[]});
    // Asked on the same connection, it is answered after that.
    await now().desktop().pendingDecisionsForSession('another');
    check(last().content).equals('Bell 1 rings.');

    answered.complete(const FakeRpcRefusal(5000, 'busy'));
    await asksNoMore();
    check((await shown()).skip(2)).deepEquals([
      ('user', 'Ring the bells.', false),
      ('assistant', 'Bell 1 rings. Bell 2 rings.', false),
    ]);
    check(last().error).isNull();
  });

  test('asked for here, stopped with its end not known, and then undone on another '
      'device, it goes here too', () async {
    final (scope, tells) = await asksHere();
    final gateway = now().gateway;
    gateway.answers['prompt.cancel'] = (_) => const FakeRpcRefusal(5000, 'busy');
    now().told.clear();
    await now().turns.stop(_chat);
    ChatMessage last() => scope.read(chatMessagesProvider).last;
    if (last().error == null) {
      await now().arrivals.stream.firstWhere((_) => last().error != null);
    }
    check(last().error!.turnMayHaveRun).isTrue();
    await asksNoMore();

    runs(const []);
    tells(11, 'session.info', {'running': false, 'pending': <Object?>[]});
    await asksNoMore();
    check((await shown()).skip(2)).deepEquals([
      ('user', 'Ring the bells.', false),
      ('assistant', 'Bell 1 rings.', false),
    ]);
    now().rows.removeRange(2, now().rows.length);
    gateway.event('stored-1', 'session.updated', {
      'revision': 9,
      'execution_generation': 2,
      'rewound_count': 1,
    });
    await asksNoMore();
    check((await shown()).skip(2)).isEmpty();
  });

  for (final (isShown, arrived, goesOn) in [
    (true, true, false),
    (false, true, false),
    (true, false, false),
    (true, true, true),
  ]) {
    test('asked for here and stopped while Hermes is away, '
        '${arrived ? 'it is there whole' : 'and never there, it stays as it is'} once '
        "Hermes is back, ended meanwhile, ${isShown ? '' : 'not '}shown then"
        "${goesOn ? ', and something else asked there since' : ''}", () async {
      final (scope, _) = await asksHere();
      final gateway = now().gateway;
      ChatMessage last() => scope.read(chatMessagesProvider).last;
      gateway.refuseSockets = true;
      await gateway.dropSockets();
      await now().turns.stop(_chat);
      if (last().error == null) {
        await now().arrivals.stream.firstWhere((_) => last().error != null);
      }
      check(last().content).equals('Bell 1 rings.');
      check(last().error!.turnMayHaveRun).isTrue();

      runs(const []);
      if (arrived) {
        now().rows.add(row(14, 'assistant', 'Bell 1 rings. Bell 2 rings.'));
        if (goesOn) {
          now().rows.addAll([
            row(15, 'user', 'And the gong?'),
            row(16, 'assistant', 'It is quiet.'),
          ]);
        }
      } else {
        now().rows.removeLast();
      }
      if (!isShown) subscribeWindow(now().events, now().turns, 'window', const []);
      gateway.refuseSockets = false;
      await gateway.onceBack(
        () => now().desktop().pendingDecisionsForSession('another'),
      );
      await asksNoMore();
      check((await shown()).skip(2)).deepEquals([
        ('user', 'Ring the bells.', false),
        (
          'assistant',
          arrived ? 'Bell 1 rings. Bell 2 rings.' : 'Bell 1 rings.',
          false,
        ),
        if (goesOn) ...[
          ('user', 'And the gong?', false),
          ('assistant', 'It is quiet.', false),
        ],
      ]);
      check(last().error?.turnMayHaveRun).equals(arrived ? null : true);
    });
  }
}
