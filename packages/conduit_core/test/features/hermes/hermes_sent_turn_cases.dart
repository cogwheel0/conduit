part of 'hermes_desktop_canonical_test.dart';

/// A message on its way into the queue stands in it from the press on.
void _sentTurnCases() {
  late _Authority gateway;
  late HermesDesktopApiService service;
  late Completer<String> asked;

  setUp(() async {
    asked = Completer();
    gateway = _Authority()..pending = [_pendingRow('adm-2', 2, text: 'Ferry')];
    gateway.handler = (method, params) {
      if (method != 'prompt.submit') return gateway.defaults(method, params);
      asked.complete(params['submission_id'] as String);
      return _Authority.silent;
    };
    service = _service(gateway);
    await service.readQueue('local-1');
  });

  /// The gateway's answer to the message.
  void answers(Map<String, Object?> answer) => gateway.incoming.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'id': gateway.sent.lastWhere(
        (frame) => frame['method'] == 'prompt.submit',
      )['id'],
      ...answer,
    }),
  );
  const admitted = {
    'result': {'admission_id': 'adm-9'},
  };

  List<String> shown() => [
    for (final turn in service.queuedTurnsFor('local-1')!)
      '${turn.id}: ${turn.text}',
  ];

  Map<String, Object?> row(String id, {String status = 'queued'}) => {
    ..._pendingRow('adm-9', 9, status: status, text: 'And the parking'),
    'input_id': id,
  };

  test('a message shows before the gateway answers, and once after', () async {
    final changed = service.queueChanges.first;
    final sending = service.queue('local-1', 'And the parking');
    check(shown()).length.equals(2);
    check(shown().last).endsWith(': And the parking');
    await changed;

    final id = await asked.future;
    final listed = service.queueChanges.first;
    gateway.event('session.info', {
      'running': true,
      'pending': [_pendingRow('adm-2', 2, text: 'Ferry'), row(id)],
    }, seq: 5);
    await listed;
    check(shown()).deepEquals(['adm-2: Ferry', 'adm-9: And the parking']);
    answers(admitted);
    await sending;
    check(shown()).length.equals(2);
  });

  test('a message the gateway refuses goes from the queue again', () async {
    final sending = service.queue('local-1', 'And the parking');
    await asked.future;
    answers({
      'error': {'code': 4000, 'message': 'refused'},
    });
    await check(sending).throws<HermesDesktopRpcException>();
    check(shown()).deepEquals(['adm-2: Ferry']);
  });

  test('a message that runs at once waits in the queue no more', () async {
    final sending = service.queue('local-1', 'And the parking');
    final id = await asked.future;
    answers(admitted);
    await sending;
    final changed = service.queueChanges.first;
    gateway.event('session.info', {
      'running': true,
      'pending': [
        row(id, status: 'started'),
        _pendingRow('adm-2', 2, text: 'Ferry'),
      ],
    }, seq: 5);
    await changed;
    check(shown()).deepEquals(['adm-2: Ferry']);
  });

  test('a gateway that lists no queue shows no message on its way, and tells '
      'of none', () async {
    final legacy = _Authority()..readyPayload = const {};
    final service = _service(
      legacy,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) =>
            (200, {'messages': <Object>[]}),
      }),
    );
    await service.readQueue('local-1');
    final told = <String>[];
    final telling = service.queueChanges.listen(told.add);
    addTearDown(telling.cancel);
    await service.queue('local-1', 'And the parking');
    await pumpEventQueue();
    check(told).isEmpty();
    check(service.queuedTurnsFor('local-1')).isNull();
  });

  test('a message that waits for a question ahead of it, and is taken out '
      'meanwhile, never goes to the gateway', () async {
    final asks = service.questionAhead('local-1');
    final sending = service.queue('local-1', 'And the parking');
    final after = service.queue('local-1', 'And the tide');
    check(shown()).length.equals(3);
    final id = service.queuedTurnsFor('local-1')![1].id;

    check(await service.removeQueuedTurn('local-1', id))
        .equals(HermesQueueOutcome.done);
    check(shown()).length.equals(2);
    check(shown().last).endsWith(': And the tide');
    // Nobody has to send it again.
    await sending;

    asks();
    check(await asked.future).not((it) => it.equals(id));
    answers(admitted);
    await after;
    check([
      for (final prompt in gateway.calls('prompt.submit')) prompt['text'],
    ]).deepEquals(['And the tide']);
    check(gateway.calls('prompt.cancel')).isEmpty();
  });

  test('a message on its way is taken out by the id the gateway gave '
      'it', () async {
    final sending = service.queue('local-1', 'And the parking');
    await asked.future;
    final removed = service.removeQueuedTurn(
      'local-1',
      service.queuedTurnsFor('local-1')!.last.id,
    );
    answers(admitted);
    await sending;
    await removed;
    check(gateway.calls('prompt.cancel').single['admission_id'])
        .equals('adm-9');
  });
}
