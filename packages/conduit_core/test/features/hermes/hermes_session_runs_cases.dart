part of 'hermes_session_parity_test.dart';

/// Whether a session counts as running, by what Hermes tells and by our messages.
void _sessionRunsCases() {
  // As a session authority tells it: idle once more as it takes the message, which
  // still waits there, and then its start. That the session runs can come much later.
  test('a session runs from its accepted message on, whatever is said before '
      'that starts', () async {
    for (final authority in [false, true]) {
      // What the new session says of itself.
      for (final running in [false, null]) {
        for (final stopped in [false, true]) {
          final gateway = _Gateway(authority: authority);
          gateway.handler = (method, _) => method == 'session.create'
              ? {
                  for (final MapEntry(:key, :value) in (gateway._answer(
                    'session.resume',
                    const {'session_id': 'stored-1'},
                  )! as Map<String, Object?>).entries)
                    if (key != 'running') key: value,
                  'running': ?running,
                }
              : null;
          final service = _service(gateway);
          final case_ = 'authority: $authority, $running, stopped: $stopped';
          await service.createDesktopSession();
          final stop = CancelToken();
          final sent = await _send(service, gateway, stop);
          await sent.acknowledged;
          await pumpEventQueue();
          Future<void> says(
            String type,
            Map<String, Object?> payload,
            HermesDesktopTurnState state,
          ) async {
            gateway.send(gateway.numbered(type, payload));
            await pumpEventQueue();
            check(because: '$case_, $type', service.turnStateFor('stored-1'))
                .equals(state);
          }

          const runs = HermesDesktopTurnState.running;
          const idle = HermesDesktopTurnState.idle;
          await says('session.info', {'running': false}, runs);
          if (stopped) {
            stop.cancel();
            await sent.events;
            check(because: case_, service.turnStateFor('stored-1')).equals(idle);
            continue;
          }
          await says('message.start', {}, runs);
          await says('message.delta', {'text': 'Low at '}, runs);
          await says('message.complete', {'text': 'Low at six.'}, runs);
          await says('session.info', {'running': false}, idle);
          check(_text(await sent.events)).startsWith('Low at');
        }
      }
    }
  });

  // Hermes takes the snapshot of a resume, and answers with it after other work: what
  // it tells of the session meanwhile comes first.
  test('a snapshot that was overtaken by what Hermes told since is not taken for '
      'the session\'s state', () async {
    const told = [
      ('session.info', {'running': false}, HermesDesktopTurnState.idle),
      ('message.start', <String, Object?>{}, HermesDesktopTurnState.running),
      ('session.info', {'running': true}, HermesDesktopTurnState.running),
      ('message.complete', {'text': 'Six.'}, HermesDesktopTurnState.running),
      ('session.info', {'running': false}, HermesDesktopTurnState.idle),
    ];
    for (final ours in [true, false]) {
      for (var taken = 0; taken <= told.length; taken++) {
        for (var answered = taken; answered <= told.length; answered++) {
          final gateway = _Gateway(authority: true);
          final service = _service(gateway);
          Future<List<HermesRunEvent>>? events;
          if (ours) {
            final sent = await _send(service, gateway);
            await sent.acknowledged;
            events = sent.events;
          } else {
            await service.readQueue('stored-1');
          }
          await pumpEventQueue();
          var state = ours
              ? HermesDesktopTurnState.running
              : HermesDesktopTurnState.idle;
          Object? snapshot;
          Future<void>? read;
          for (var n = 0; n <= told.length; n++) {
            if (n == taken) {
              gateway.handler = (method, params) {
                if (method != 'session.resume') return null;
                snapshot = {
                  ...gateway._answer(method, params)! as Map<String, Object?>,
                  // From the start until all is stored.
                  'running': n > 1 && n < told.length,
                };
                return _Gateway.silent;
              };
              read = service.readQueue('stored-1');
              await pumpEventQueue();
            }
            if (n == answered) {
              gateway.current.incoming.add(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': gateway.unanswered,
                  'result': snapshot,
                }),
              );
              await read;
              await pumpEventQueue();
            }
            check(
              because: 'ours: $ours, taken: $taken, answered: $answered, at $n',
              service.turnStateFor('stored-1'),
            ).equals(state);
            if (n == told.length) break;
            final (type, payload, after) = told[n];
            gateway.send(gateway.numbered(type, payload));
            await pumpEventQueue();
            // An accepted message counts as running before it starts.
            state = ours && n == 0 ? HermesDesktopTurnState.running : after;
          }
          await events;
        }
      }
    }
  });

  test('an accepted message that is over before it starts leaves the session as '
      'Hermes said last', () async {
    for (final (what, said, state) in [
      ('stopped', const <bool>[], HermesDesktopTurnState.idle),
      ('stopped', const [false], HermesDesktopTurnState.idle),
      ('cancelled elsewhere', const [false], HermesDesktopTurnState.idle),
      // Another message runs by then.
      ('stopped', const [false, true], HermesDesktopTurnState.running),
      ('cancelled elsewhere', const [false, true], HermesDesktopTurnState.running),
    ]) {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway);
      final stop = CancelToken();
      final sent = await _send(service, gateway, stop);
      await sent.acknowledged;
      await pumpEventQueue();
      for (final running in said) {
        gateway.send(gateway.numbered('session.info', {'running': running}));
      }
      await pumpEventQueue();
      check(service.turnStateFor('stored-1'))
          .equals(HermesDesktopTurnState.running);
      if (what == 'stopped') {
        stop.cancel();
      } else {
        gateway.send({
          ...gateway.numbered('message.complete', {'outcome': 'cancelled'}),
          'admission_id': 'adm-1',
        });
      }
      await sent.events;
      check(because: '$what, $said', service.turnStateFor('stored-1'))
          .equals(state);
    }
  });

  test('a session runs until the last accepted message of two is over', () async {
    final gateway = _Gateway(authority: true);
    final service = _service(gateway);
    var admissions = 0;
    gateway.handler = (method, _) => method == 'prompt.submit'
        ? {'admission_id': 'adm-${++admissions}'}
        : null;
    Future<HermesDesktopTurnState> says(
      String type,
      Map<String, Object?> payload, [
      String? admission,
    ]) async {
      gateway.send({
        ...gateway.numbered(type, payload),
        'admission_id': ?admission,
      });
      await pumpEventQueue();
      return service.turnStateFor('stored-1');
    }

    Future<Future<List<HermesRunEvent>>> send(String text) async {
      final response = await service.streamDesktopResponse(
        HermesChatInput.text(text),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
      );
      final events = response.events.toList();
      await pumpEventQueue();
      return events;
    }

    const runs = HermesDesktopTurnState.running;
    final first = await send('Tide tables for Saturday?');
    final second = await send('And for Sunday?');
    check(await says('message.start', {}, 'adm-1')).equals(runs);
    check(await says('message.complete', {'text': 'Six.'}, 'adm-1')).equals(runs);
    // Between the two.
    check(await says('session.info', {'running': false})).equals(runs);
    check(_text(await first)).isA<String>();
    check(service.turnStateFor('stored-1')).equals(runs);
    check(await says('message.start', {}, 'adm-2')).equals(runs);
    check(await says('message.complete', {'text': 'Seven.'}, 'adm-2')).equals(runs);
    check(await says('session.info', {'running': false}))
        .equals(HermesDesktopTurnState.idle);
    await second;
  });
}
