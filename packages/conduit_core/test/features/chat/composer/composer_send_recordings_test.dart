import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_send_recordings.dart';
import 'package:test/test.dart' show test;

void main() {
  test('a send the services took discards exactly the recordings the draft '
      'held when it started; a refused one keeps them', () async {
    final discarded = <String>[];
    Future<void> discard(String id) async => discarded.add(id);
    final sends = NativeSendRecordings();

    sends.note(1, Future.value(['rec-a', 'rec-b']), discard);
    sends.note(2, Future.value(['rec-c']), discard);

    check(await sends.settle(2, accepted: false)).isTrue();
    check(discarded).isEmpty();

    check(await sends.settle(1, accepted: true)).isTrue();
    check(discarded).deepEquals(['rec-a', 'rec-b']);

    // Settled once: a second answer for the same send does nothing.
    check(await sends.settle(1, accepted: true)).isTrue();
    check(discarded).deepEquals(['rec-a', 'rec-b']);
  });

  test('a recording read or discard that fails says so, and a send never '
      'noted discards nothing', () async {
    final sends = NativeSendRecordings();
    check(await sends.settle(7, accepted: true)).isTrue();

    sends.note(
      8,
      Future<List<String>>.error(StateError('read failed')),
      (_) async {},
    );
    check(await sends.settle(8, accepted: true)).isFalse();

    sends.note(9, Future.value(['rec-d']), (_) async {
      throw StateError('discard failed');
    });
    check(await sends.settle(9, accepted: true)).isFalse();
  });

  test('two sends settled out of order each discard only their own', () async {
    final discarded = <String>[];
    Future<void> discard(String id) async => discarded.add(id);
    final sends = NativeSendRecordings();
    sends.note(11, Future.value(['rec-a']), discard);
    sends.note(12, Future.value(['rec-b']), discard);

    check(await sends.settle(12, accepted: false)).isTrue();
    check(await sends.settle(11, accepted: true)).isTrue();
    check(discarded).deepEquals(['rec-a']);
  });

  test('a send noted again while its number is pending discards nothing, '
      'whichever answer comes', () async {
    final discarded = <String>[];
    Future<void> discard(String id) async => discarded.add(id);
    final sends = NativeSendRecordings();
    sends.note(1, Future.value(['rec-a']), discard);
    sends.note(1, Future.value(['rec-b']), discard);

    check(await sends.settle(1, accepted: true)).isTrue();
    check(await sends.settle(1, accepted: false)).isTrue();
    check(discarded).isEmpty();
  });
}
