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
    await _settle();
    final own = gateway().calls('prompt.submit').single['submission_id'];
    final mine = _pendingRow('adm-1', 5, inputId: '$own');
    for (final (seq, (pending, queued)) in [
      ([mine], const <String>[]),
      ([mine, _pendingRow('adm-2', 6)], ['adm-2']),
      ([_pendingRow('adm-0', 1, status: 'started'), mine], ['adm-1']),
      ([_pendingRow('adm-0', 1), mine], ['adm-0', 'adm-1']),
      (
        [_pendingRow('adm-1', 5, status: 'started', inputId: '$own')],
        const <String>[],
      ),
    ].indexed) {
      gateway().event('session.info', {
        'running': pending.first['status'] == 'started',
        'pending': pending,
      }, seq: seq + 1);
      await _settle();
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
      seq: 9,
    );
    await done;
  });
}
