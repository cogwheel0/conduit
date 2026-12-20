/// A sign-in page for a server not saved yet follows the routing chosen for
/// it, and a sign-in page waits for the saved servers before it loads
/// (#1864): what the web view rule is made from must hold both.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  TailscaleRouter notReady() => TailscaleRouter()
    ..updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(state: TailscaleConnectionState.needsLogin),
    )
    ..setServerOverrides(const []);

  test('a draft held counts as saved until it is let go, whatever the saved '
      'servers do meanwhile', () {
    final router = notReady();
    final draft = Uri.parse('https://draft.internal.lan/auth');

    final letGo = router.holdDraft(
      'https://draft.internal.lan',
      ServerTailscaleRouting.always,
    );
    check(router.webViewRefusedDomains()).contains('draft.internal.lan');
    check(router.decide(draft))
        .isA<TailscaleRefusedRoute>()
        .has((it) => it.always, 'always')
        .isTrue();

    // The saved servers change while the page is open: the draft stays.
    router.setServerOverrides([
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.auto),
    ]);
    check(router.webViewRefusedDomains()).contains('draft.internal.lan');

    letGo();
    check(router.webViewRefusedDomains())
        .not((it) => it.contains('draft.internal.lan'));
    check(router.decide(draft)).isA<TailscaleDirectRoute>();
    // Letting go twice changes nothing.
    letGo();
  });

  test('holding and letting go of a draft is told as a change', () async {
    final router = notReady();
    var changes = 0;
    final listening = router.changes.listen((_) => changes++);
    addTearDown(listening.cancel);

    final letGo = router.holdDraft(
      'https://draft.internal.lan',
      ServerTailscaleRouting.always,
    );
    letGo();
    await pumpEventQueue();

    check(changes).equals(2);
  });

  group('waiting for the saved servers', () {
    test('ends at once when they are read', () {
      fakeAsync((time) {
        final router = notReady();
        var done = false;
        router.waitForServers().then((_) => done = true);
        time.flushMicrotasks();
        check(done).isTrue();
      });
    });

    test('ends when they are read', () {
      fakeAsync((time) {
        final router = notReady()
          ..setServerOverrides(const [], complete: false);
        var done = false;
        router.waitForServers().then((_) => done = true);
        time.elapse(const Duration(seconds: 1));
        check(done).isFalse();

        router.setServerOverrides(const []);
        time.flushMicrotasks();
        check(done).isTrue();
      });
    });

    test('ends after the node wait when they are never read', () {
      fakeAsync((time) {
        final router = notReady()
          ..setServerOverrides(const [], complete: false);
        var done = false;
        router.waitForServers().then((_) => done = true);
        time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
        check(done).isFalse();
        time.elapse(const Duration(milliseconds: 1));
        check(done).isTrue();
      });
    });
  });
}
