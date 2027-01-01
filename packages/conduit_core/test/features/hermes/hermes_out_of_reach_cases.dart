part of 'hermes_session_parity_test.dart';

/// Whether there is a network, which comes [back].
final class _Online extends Notifier<bool> {
  @override
  bool build() => false;

  void back() => state = true;
}

typedef _DropMidTurn =
    Future<
      ({
        Future<List<HermesRunEvent>> events,
        HermesDesktopApiService service,
        List<String> transcriptChanges,
      })
    >
    Function(
      _Gateway gateway, {
      _Rest? rest,
      AppLifecyclePort? lifecycle,
      Object? away,
      CancelToken? cancelToken,
    });

/// A turn whose gateway stays out of reach after its socket drops.
void _outOfReachCases(_DropMidTurn dropMidTurn) {
  List<bool> reach(List<HermesRunEvent> events) => [
    for (final event in events.whereType<HermesReach>()) event.reached,
  ];

  /// Ordering: the socket drops, and the network is not back for the first
  /// tries. The turn stays open and says nothing of its end; the gateway, once
  /// reached, says that it is over.
  fakeTimeTest('waits for a gateway it can\'t reach, and ends as that one '
      'says', () async {
    final gateway = _Gateway()..running = true;
    final dropped = await dropMidTurn(
      gateway,
      away: const SocketException('Network is unreachable'),
    );
    await Future<void>.delayed(const Duration(seconds: 20));
    check(gateway.tried).isGreaterThan(3);
    gateway
      ..running = false
      ..away = null;

    final events = await dropped.events;

    check(events.whereType<HermesRunError>()).isEmpty();
    check(events.last).isA<HermesRunDone>();
    check(reach(events)).deepEquals([false, true]);
    check(dropped.transcriptChanges).deepEquals(['stored-1']);
  });

  /// Ordering: the socket drops, the first tries fail, and the next one comes only once
  /// something else opened a socket, over which the turn goes on.
  for (final replays in [true, false]) {
    fakeTimeTest('${replays ? 'misses no words' : 'says that words are missing'} '
        'where its answer goes on before it asks for them', () async {
      final gateway = _Gateway(authority: true, epoch: 'ep-1')..running = true;
      final dropped = await dropMidTurn(
        gateway,
        away: const SocketException('Network is unreachable'),
      );
      await Future<void>.delayed(const Duration(seconds: 5));
      check(gateway.tried).isGreaterThan(1);

      final since = [
        gateway.numbered('message.delta', {'text': 'tables '}),
      ];
      gateway
        ..away = null
        ..handler = (method, params) => switch (method) {
          'session.events.since' => {
            'events': [
              for (final event in since)
                if ((event['seq']! as int) > (params['last_seen'] as int)) event,
            ],
            'truncated': !replays,
            'epoch': 'ep-1',
          },
          'prompt.receipt' => {'status': 'started'},
          _ => null,
        };
      await dropped.service.readQueue('stored-1');
      since.add(gateway.numbered('message.delta', {'text': 'are posted.'}));
      gateway.send(since.last);
      await Future<void>.delayed(const Duration(seconds: 30));
      gateway
        ..send(gateway.numbered('message.complete', const {}))
        ..send(gateway.numbered('session.info', {'running': false}));

      final events = await dropped.events;
      check(_text(events))
          .equals(replays ? 'Tide tables are posted.' : 'Tide are posted.');
      check([for (final it in events.whereType<HermesWordsMissed>()) it.missed])
          .deepEquals([true, if (replays) false]);
      check(gateway.calls('session.events.since').first['last_seen']).equals(2);
      check(dropped.transcriptChanges.isEmpty).equals(replays);
    });
  }

  fakeTimeTest('says that the end is not known once it was out of reach for '
      'long, and at once where it is refused', () async {
    for (final (away, tries) in [
      (
        const SocketException('Network is unreachable'),
        kHermesReachDelays.length + 1,
      ),
      (StateError('Hermes requires a sign-in.'), 1),
    ]) {
      final gateway = _Gateway()..running = true;
      final dropped = await dropMidTurn(gateway, away: away);
      final events = await dropped.events;

      check(gateway.tried).equals(tries);
      check(events.whereType<HermesRunError>().single.code)
          .equals(AnswerErrorCode.hermesUnsure);
    }
  });

  /// Ordering: the turn ends unheard, out of reach; then the network is back.
  /// The chat no longer counts as running from its end on, and is read again
  /// once a socket stands: also where the first try for one fails, and where one
  /// stood all along, over which Hermes gave no answer.
  for (final stands in [false, true]) {
    fakeTimeTest('has its chat read again as the network comes back, and shows '
        'no turn until then${stands ? ', its socket still up' : ''}', () async {
      final gateway = _Gateway(authority: stands)..running = true;
      final dropped = await dropMidTurn(
        gateway,
        away: stands ? null : const SocketException('Network is unreachable'),
      );
      if (stands) {
        gateway.handler = (method, _) =>
            method == 'prompt.receipt' ? _Gateway.silent : null;
      }
      final online = NotifierProvider<_Online, bool>(_Online.new);
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(dropped.service),
          isOnlineProvider.overrideWith((ref) => ref.watch(online)),
        ],
      );
      addTearDown(container.dispose);
      final read = <String>[];
      container
        ..listen(isOnlineProvider, (_, _) {})
        ..listen(hermesDesktopTranscriptChangesProvider, (_, next) {
          if (next.value case final change?) read.add(change.storedId);
        });

      await dropped.events;
      check(dropped.service.turnStateFor('stored-1'))
          .equals(HermesDesktopTurnState.idle);
      await Future<void>.delayed(const Duration(minutes: 1));
      read.clear();

      final sockets = gateway.sockets.length;
      container.read(online.notifier).back();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!stands) check(read).isEmpty();
      gateway.away = null;
      await Future<void>.delayed(const Duration(seconds: 5));
      check(read).deepEquals(['stored-1']);
      check(gateway.sockets).length.equals(stands ? sockets : sockets + 1);
    });
  }

  /// Ordering: a gateway takes each new socket, and drops it as it is asked for
  /// the session. A pause lies between the tries, and the turn is told that the
  /// gateway is out of reach, once.
  fakeTimeTest('one that takes the socket and drops it is tried again after a '
      'pause each time', () async {
    final gateway = _Gateway()..running = true;
    final dropped = await dropMidTurn(gateway);
    gateway.handler = (method, params) {
      if (method != 'session.resume' || gateway.sockets.length > 30) {
        return null;
      }
      scheduleMicrotask(gateway.drop);
      return _Gateway.silent;
    };

    final events = await dropped.events;

    // The turn's first socket, and one for each try.
    check(gateway.sockets).length.equals(kHermesReachDelays.length + 2);
    check(reach(events)).deepEquals([false]);
    check(events.whereType<HermesRunError>().single.code)
        .equals(AnswerErrorCode.hermesUnsure);
  });

  /// A stop ends the wait for the gateway too: nothing tries it afterwards.
  fakeTimeTest(
    'one that is out of reach is not tried again after a stop',
    () async {
      final gateway = _Gateway()..running = true;
      final cancelToken = CancelToken();
      final dropped = await dropMidTurn(
        gateway,
        away: const SocketException('Network is unreachable'),
        cancelToken: cancelToken,
      );
      await Future<void>.delayed(const Duration(seconds: 5));
      final before = gateway.tried;
      check(before).isGreaterThan(1);
      cancelToken.cancel();

      final events = await dropped.events;
      await Future<void>.delayed(const Duration(minutes: 5));
      check(gateway.tried).equals(before);
      check(
        events.whereType<HermesRunError>().where(
          (it) => it.code == AnswerErrorCode.hermesUnsure,
        ),
      ).isEmpty();
    },
  );

  group('and a gateway that can\'t say whether the prompt ran', () {
    const prompt = {
      'id': 11,
      'role': 'user',
      'content': 'Tide tables for Saturday?',
    };
    const reply = {'id': 12, 'role': 'assistant', 'content': 'Low at six.'};
    const step = {
      'id': 12,
      'role': 'assistant',
      'content': 'I look it up.',
      'tool_calls': [
        {
          'id': 'call-1',
          'type': 'function',
          'function': {'name': 'web_search', 'arguments': '{}'},
        },
      ],
    };

    /// The turn's events, in a chat that had the rows [before] as it was sent,
    /// and [after] once the socket was back.
    Future<List<HermesRunEvent>> events({
      List<Map<String, Object?>> before = const [],
      required List<Map<String, Object?>> after,
      Object? Function(int asked)? receipt,
      _Gateway? gateway,
    }) async {
      gateway ??= _Gateway(authority: true);
      final rest = _Rest()..messages = before;
      final dropped = await dropMidTurn(gateway, rest: rest);
      // The turn reads the newest row beside its submit.
      await pumpEventQueue();
      rest.messages = after;
      var asked = 0;
      gateway.handler = (method, _) => method == 'prompt.receipt'
          ? (receipt ?? (_) => throw 'storage_unavailable')(++asked)
          : null;
      return dropped.events;
    }

    for (final (what, before, after, whole) in [
      (
        'has the whole reply',
        const <Map<String, Object?>>[],
        [prompt, reply],
        true,
      ),
      (
        'has only a step of it',
        const <Map<String, Object?>>[],
        [prompt, step],
        false,
      ),
      (
        'has the whole reply to words asked before',
        [
          {...prompt, 'id': 1},
          {...reply, 'id': 2},
        ],
        [
          {...prompt, 'id': 1},
          {...reply, 'id': 2},
          prompt,
          reply,
        ],
        true,
      ),
      (
        'has the same words from earlier',
        [prompt, reply],
        [prompt, reply],
        false,
      ),
    ]) {
      fakeTimeTest('goes by the chat, which $what', () async {
        final errors = (await events(
          before: before,
          after: after,
        )).whereType<HermesRunError>();
        if (whole) {
          check(errors).isEmpty();
        } else {
          check(errors.single.code).equals(AnswerErrorCode.hermesUnsure);
        }
      });
    }

    /// Ordering: the socket drops mid-turn, and Hermes is lost again while it is
    /// asked for the prompt's receipt. The turn waits, takes the session up again,
    /// and ends by the receipt that it gets then.
    for (final drops in [false, true]) {
      fakeTimeTest('is asked again after a wait where that question '
          '${drops ? 'loses the socket' : 'times out'}', () async {
        final gateway = _Gateway(authority: true);
        final got = await events(
          gateway: gateway,
          after: const [],
          receipt: (asked) {
            if (asked > 1) {
              return {'admission_id': 'adm-1', 'status': 'terminal'};
            }
            if (drops) scheduleMicrotask(gateway.drop);
            return _Gateway.silent;
          },
        );
        check(got.whereType<HermesRunError>()).isEmpty();
        check(got.last).isA<HermesRunDone>();
        check(reach(got)).deepEquals([false, true]);
        // As it was sent, after the drop, and after the wait.
        check(gateway.calls('session.resume')).length.equals(3);
      });
    }
  });

  /// Ordering: the socket drops while the app is in the background, where the
  /// phone gives it no network. Nothing ends the turn there; as the app comes to
  /// the front it is tried at once, and again a moment later.
  fakeTimeTest('is not ended in the background, and is tried at once as the '
      'app comes back', () async {
    final lifecycle = FakeAppLifecycle()..emit(AppLifecyclePhase.paused);
    final gateway = _Gateway()..running = true;
    final dropped = await dropMidTurn(
      gateway,
      lifecycle: lifecycle,
      away: const SocketException('Failed host lookup'),
    );
    var ended = false;
    unawaited(dropped.events.then((_) => ended = true));
    await Future<void>.delayed(const Duration(minutes: 30));
    check(ended).isFalse();

    final before = gateway.tried;
    lifecycle.emit(AppLifecyclePhase.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    check(gateway.tried).isGreaterThan(before);
    check(ended).isFalse();
    gateway
      ..running = false
      ..away = null;
    await Future<void>.delayed(const Duration(seconds: 5));
    final events = await dropped.events;
    check(events.whereType<HermesRunError>()).isEmpty();
  });
}
