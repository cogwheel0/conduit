part of '../push_coordinator_test.dart';

/// Keys the platform no longer lists, while their accounts' records still
/// name them: the iOS ledger repairs an unreadable removal list by deleting
/// every key, during one account's setup.
void _lostKeysTests() {
  group('keys the platform lost', () {
    test('every account whose key went is set up again, not only the one '
        'whose setup found it', () async {
      final h = await _Harness.start(targets: [_owui, _hermes]);
      await h.coordinator.setEnabled(true);
      final hermesSid = h.record(_hermes.scope).sid;

      h.platform.subscriptions.clear();
      await h.coordinator.retry(_owui.scope);

      await h.until(
        () =>
            h.record(_hermes.scope).sid != hermesSid &&
            h.status(_hermes.scope) == PushStatus.on,
        timeout: const Duration(seconds: 1),
      );
      check(h.platform.subscriptions.values.map((keys) => keys.scope).toSet())
          .deepEquals({_owui.scope, _hermes.scope});
    });
  });
}
