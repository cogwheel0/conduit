part of 'hermes_desktop_canonical_test.dart';

/// A `PendingAdmission` row as a session authority lists it.
Map<String, Object?> _pendingRow(
  String id,
  int sequence, {
  String status = 'queued',
  String text = '',
  List<String> controls = const ['steer', 'replace'],
  bool steering = false,
  String? inputId,
  String? displayKind,
}) => {
  'admission_id': id,
  'ref': {'profile_id': 'default', 'session_id': 'local-1'},
  'sequence': sequence,
  'status': status,
  'outcome': null,
  'authority_epoch': 1,
  'execution_generation': status == 'queued' ? null : 2,
  'input_id': inputId ?? 'sub-$id',
  'text': text,
  'controls': controls,
  'steering': steering,
  'display_kind': ?displayKind,
};

/// A turn sent from here, in the gateway's list of what waits.
void _ownTurnCases(
  _Authority Function() gateway,
  HermesDesktopApiService Function() service,
) {
  test('is no queued message while the gateway is about to run it, and is one '
      'behind another', () async {
    await service().readQueue('local-1');
    final turn = await service().streamDesktopResponse(
      HermesChatInput.text('hello'),
      sessionId: 'local-1',
      options: const HermesDesktopSessionOptions(),
    );
    final done = turn.events.drain<void>();
    final own = gateway().calls('prompt.submit').single['submission_id'];
    final mine = _pendingRow('adm-1', 5, inputId: '$own');
    for (final (seq, (pending, queued)) in [
      ([mine], const <String>[]),
      ([mine, _pendingRow('adm-2', 6)], ['adm-2']),
      ([_pendingRow('adm-0', 1), mine], ['adm-0', 'adm-1']),
      // Hidden or not, what is first goes first.
      ([_pendingRow('adm-0', 1, displayKind: 'hidden'), mine], ['adm-1']),
      // It holds the queue until somebody says what becomes of it.
      ([_pendingRow('adm-0', 1, status: 'unknown'), mine], ['adm-1']),
      // Last, as an idle session after a running one ends the turn.
      ([_pendingRow('adm-0', 1, status: 'started'), mine], ['adm-1']),
      (
        [_pendingRow('adm-1', 5, status: 'started', inputId: '$own')],
        const <String>[],
      ),
    ].indexed) {
      // The service hears each event before this does.
      final taken = service().rpc.events.first;
      gateway().event('session.info', {
        'running': pending.first['status'] == 'started',
        'pending': pending,
      }, seq: seq + 1);
      await taken;
      check(
        because: '$seq',
        service().queuedTurnsFor('local-1')!.map((turn) => turn.id),
      ).deepEquals(queued);
    }
    gateway().event('message.start', {}, admission: 'adm-1');
    gateway().event('message.complete', {'text': 'Hi.'}, admission: 'adm-1');
    gateway().event(
      'session.info',
      {'running': false, 'pending': <Object?>[]},
      admission: 'adm-1',
      seq: 20,
    );
    await done;
  });

  // Nothing tells it in the chat any more, so the queue has it again.
  for (final lost in ['receipt', 'submit']) {
    test('is a queued message again when its $lost stays unanswered', () async {
      await service().readQueue('local-1');
      Iterable<String> queued() =>
          service().queuedTurnsFor('local-1')?.map((turn) => turn.id) ??
          const [];
      var submits = 0;
      void waits(Object? submissionId) => gateway().pending = [
        _pendingRow('adm-1', 5, inputId: '$submissionId'),
        _pendingRow('adm-2', 6),
      ];
      gateway().handler = (method, params) {
        switch (method) {
          case 'prompt.submit' when lost == 'submit':
            waits(params['submission_id']);
            if (submits++ == 0) {
              scheduleMicrotask(
                () => gateway().incoming.addError(StateError('gone')),
              );
              return _Authority.silent;
            }
            check(queued()).isEmpty();
            throw const _Refusal(-32000, 'storage_unavailable');
          case 'prompt.receipt':
            check(queued()).isEmpty();
            throw const _Refusal(-32000, 'storage_unavailable');
        }
        return gateway().defaults(method, params);
      };
      final again = service().queueChanges
          .where((_) => queued().isNotEmpty)
          .first;
      final turn = await service().streamDesktopResponse(
        HermesChatInput.text('hello'),
        sessionId: 'local-1',
        options: const HermesDesktopSessionOptions(),
      );
      final events = turn.events.toList();
      if (lost == 'receipt') {
        waits(gateway().calls('prompt.submit').single['submission_id']);
        gateway().incoming.addError(StateError('gone'));
      }
      check((await events).whereType<HermesRunError>().single.code)
          .equals(AnswerErrorCode.hermesUnsure);
      await again.timeout(const Duration(seconds: 5));
      check(queued()).deepEquals(['adm-1', 'adm-2']);

      // Its question is in the chat already, the other's is not.
      final began = <String>[];
      final told = service().startedTurns.listen(
        (started) => began.add(started.turn.id),
      );
      addTearDown(told.cancel);
      gateway().event('session.info', {
        'running': false,
        'pending': gateway().pending,
      }, seq: 40);
      await _settle();
      check(queued()).deepEquals(['adm-1', 'adm-2']);
      for (final id in ['adm-1', 'adm-2']) {
        gateway().event('message.start', {}, admission: id);
      }
      await _settle();
      check(began).deepEquals(['adm-2']);
    });
  }
}

void _undoCases() {
  test('an undo elsewhere has the chat read again, one from here does not',
      () async {
    final gateway = _Authority();
    void undone() => gateway.event('session.updated', {
      'operation': 'rewind',
      'rewound_count': 2,
      'revision': 4,
    });
    gateway.handler = (method, params) {
      if (method == 'session.mutate' && params['operation'] == 'rewind') {
        undone();
        return {'rewound_count': 2, 'revision': 4};
      }
      return gateway.defaults(method, params);
    };
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) => (
          200,
          {
            'messages': [
              {'id': 7, 'role': 'user', 'content': 'Plan the trip'},
              {'id': 8, 'role': 'assistant', 'content': 'Done.'},
            ],
          },
        ),
      }),
    );
    await service.createDesktopSession();
    final changed = <String>[];
    service.transcriptChanges.listen(changed.add);

    await service.undoLastTurn('local-1', rowId: 7);
    await pumpEventQueue();
    check(changed).isEmpty();

    undone();
    await pumpEventQueue();
    check(changed).deepEquals(['local-1']);
    check(service.takeShortenedTranscript('local-1')).isTrue();
  });
}
