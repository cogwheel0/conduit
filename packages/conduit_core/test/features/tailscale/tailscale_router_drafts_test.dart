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

  test('a draft held set to Always is refused by the web view rule until it '
      'is let go, whatever the saved servers do meanwhile', () {
    final router = notReady();

    final letGo = router.holdDraft(
      'https://draft.internal.lan',
      ServerTailscaleRouting.always,
    );
    check(router.webViewRefusedDomains()).contains('draft.internal.lan');

    // The saved servers change while the page is open: the draft stays,
    // and Always wins over a host saved as Direct only.
    router.setServerOverrides([
      (
        url: 'https://draft.internal.lan:8443',
        routing: ServerTailscaleRouting.never,
      ),
    ]);
    check(router.webViewRefusedDomains()).contains('draft.internal.lan');
    check(router.webViewExcludedDomains())
        .not((it) => it.contains('draft.internal.lan'));

    letGo();
    check(router.webViewRefusedDomains())
        .not((it) => it.contains('draft.internal.lan'));
    check(router.webViewExcludedDomains()).contains('draft.internal.lan');
    // Letting go twice changes nothing.
    letGo();
  });

  // A request is routed for everything that makes one, so a page's draft
  // changes only the web view rule.
  test('no draft changes how a request is routed; Always and Direct only '
      'change the web view rule', () async {
    final router = notReady()
      ..setServerOverrides([
        (url: 'http://ai.internal.lan', routing: ServerTailscaleRouting.always),
      ]);
    final refused = router.webViewRefusedDomains();
    final excluded = router.webViewExcludedDomains();
    var changes = 0;
    final listening = router.changes.listen((_) => changes++);
    addTearDown(listening.cancel);

    final holds = [
      router.holdDraft(
        'http://ai.internal.lan:8080',
        ServerTailscaleRouting.auto,
      ),
      router.holdDraft(
        'https://nas.tail1234.ts.net',
        ServerTailscaleRouting.never,
      ),
      router.holdDraft(
        'https://draft.internal.lan',
        ServerTailscaleRouting.always,
      ),
    ];
    // Another port on a host saved as Always is still Always.
    check(router.decide(Uri.parse('http://ai.internal.lan:8080/api')))
        .isA<TailscaleRefusedRoute>()
        .has((it) => it.always, 'always')
        .isTrue();
    // The tailnet still needs the node.
    check(router.decide(Uri.parse('https://nas.tail1234.ts.net/')))
        .isA<TailscaleRefusedRoute>();
    // A request to the draft's own address follows what is saved.
    check(router.decide(Uri.parse('https://draft.internal.lan/')))
        .isA<TailscaleDirectRoute>();
    check(router.webViewExcludedDomains())
        .deepEquals([...excluded, 'nas.tail1234.ts.net']);
    check(router.webViewRefusedDomains())
        .deepEquals([...refused, 'draft.internal.lan']);

    for (final letGo in holds) {
      letGo();
    }
    await pumpEventQueue();
    check(changes).equals(0);
  });

  // While a saved-server list that may hold an Always server is unread,
  // the web view rule covers every host; a draft set to Direct only keeps
  // its own host out of it, and opens no other.
  test('held back, a draft set to Direct only keeps its own host out of the '
      'rule, unless a server set to Always is on it', () {
    final router = notReady()
      ..setServerOverrides([
        (url: 'http://ai.internal.lan', routing: ServerTailscaleRouting.always),
      ], heldBack: true);
    final letGo = router.holdDraft(
      'https://direct.internal.lan',
      ServerTailscaleRouting.never,
    );
    final shielded = router.holdDraft(
      'https://ai.internal.lan:8443',
      ServerTailscaleRouting.never,
    );
    router.holdDraft('https://auto.internal.lan', ServerTailscaleRouting.auto);
    // Its own scheme and port alone: the unread list may hold an Always
    // server on another one of that host.
    const own = {
      'https://direct.internal.lan:443',
      'wss://direct.internal.lan:443',
    };
    check(router.heldBackDirectHosts).deepEquals(own);
    for (final (url, left) in const [
      ('http://direct.internal.lan', 'direct.internal.lan:80'),
      ('http://10.1:8080', '10.0.0.1:8080'),
      ('http://[fd12::5]:3000', '[fd12::5]:3000'),
      // Rules Chromium would refuse, the whole list with them, or read as
      // more than the one origin.
      ('http://direct.internal.lan:0', null),
      ('http://direct.internal.lan:65536', null),
      ('http://10.0.0.1:0', null),
      ('http://*.internal.lan', null),
      ('http://a,internal.lan', null),
      ('http://.internal.lan', null),
      ('http://a..internal.lan', null),
    ]) {
      final other = router.holdDraft(url, ServerTailscaleRouting.never);
      check(because: url, router.heldBackDirectHosts).deepEquals({
        ...own,
        if (left != null) ...{'http://$left', 'ws://$left'},
      });
      other();
      check(because: url, router.heldBackDirectHosts).deepEquals(own);
    }
    // Its requests name their own routing; another host's do not.
    check(
      router.decide(
        Uri.parse('https://direct.internal.lan/'),
        explicitOverride: ServerTailscaleRouting.never,
      ),
    ).isA<TailscaleDirectRoute>();
    check(
      router.decide(Uri.parse('https://other.internal.lan/'), waited: true),
    ).isA<TailscaleRefusedRoute>();

    letGo();
    shielded();
    check(router.heldBackDirectHosts).isEmpty();

    // Not held back, it is left out of the usual rule instead.
    router
      ..setServerOverrides(const [])
      ..holdDraft('https://direct.internal.lan', ServerTailscaleRouting.never);
    check(router.heldBackDirectHosts).isEmpty();
  });

  test('a draft set to Direct only is left out of the rule as a server saved '
      'so is, until it is let go; never one a server set to Always is on or '
      'under', () {
    const always = [
      (
        url: 'https://ai.tail1234.ts.net',
        routing: ServerTailscaleRouting.always,
      ),
      (
        url: 'https://chat.nas.tail1234.ts.net',
        routing: ServerTailscaleRouting.always,
      ),
    ];
    for (final host in [
      'direct.tail1234.ts.net',
      '100.64.1.2',
      'ai.tail1234.ts.net',
      'nas.tail1234.ts.net',
    ]) {
      final saved = notReady()
        ..setServerOverrides([
          (url: 'https://$host:8443', routing: ServerTailscaleRouting.never),
          ...always,
        ]);
      final router = notReady()..setServerOverrides(always);
      List<List<String>> rule(TailscaleRouter router) => [
        router.webViewExcludedDomains(),
        router.webViewProxiedDomains(),
        router.webViewRefusedProxiedDomains(),
      ];
      final before = rule(router);

      final letGo = router.holdDraft(
        'https://$host:8443',
        ServerTailscaleRouting.never,
      );
      check(because: host, rule(router)).deepEquals(rule(saved));
      letGo();
      check(because: host, rule(router)).deepEquals(before);
    }
  });

  test('a host with an empty label is never left out of the rule, saved or '
      'not: it would name every host under it', () {
    for (final host in ['.tail1234.ts.net', 'a..tail1234.ts.net']) {
      const never = ServerTailscaleRouting.never;
      final saved = notReady()
        ..setServerOverrides([(url: 'https://$host', routing: never)]);
      final draft = notReady()..holdDraft('https://$host', never);
      for (final router in [saved, draft]) {
        check(because: host, router.webViewExcludedDomains())
            .deepEquals(notReady().webViewExcludedDomains());
        check(because: host, router.webViewRefusedProxiedDomains())
            .deepEquals(notReady().webViewRefusedProxiedDomains());
      }
    }
  });

  // `100.64.1.2..` is a name, whose key reads as the address.
  test('an address let go of no longer counts as one for a name with its '
      'key', () {
    List<String> refused(TailscaleRouter router) {
      router.setServerOverrides(const [
        (url: 'https://100.64.1.2..', routing: ServerTailscaleRouting.never),
      ]);
      return router.webViewRefusedProxiedDomains();
    }

    final router = notReady();
    router.holdDraft('https://100.64.1.2', ServerTailscaleRouting.never)();
    router.holdDraft('https://100.64.1.2', ServerTailscaleRouting.auto);
    check(refused(router)).deepEquals(refused(notReady()));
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

  test('a saved-server list keeps a page out of a web view only when it could '
      'not be read and nothing else does', () {
    const unread = TailscaleRefusalReason.savedServersUnread;
    const never = ServerTailscaleRouting.never;
    const always = ServerTailscaleRouting.always;
    const auto = ServerTailscaleRouting.auto;
    const own = 'https://chat.example/auth';
    const provider = 'https://idp.example.org/authorize';
    const tailnet = 'https://box.tail1234.ts.net/';
    const off = TailscaleConfig();
    const on = TailscaleConfig(enabled: true);
    const needsLogin = TailscaleStatus(
      state: TailscaleConnectionState.needsLogin,
    );
    final router = TailscaleRouter();
    void given({
      TailscaleConfig config = off,
      TailscaleStatus status = const TailscaleStatus(),
      bool complete = true,
      bool heldBack = true,
      List<({String url, ServerTailscaleRouting routing})> saved = const [],
    }) => router
      ..updateState(config: config, status: status)
      ..setServerOverrides(saved, complete: complete, heldBack: heldBack);
    void says(
      TailscaleRefusalReason? reason,
      String page, {
      ServerTailscaleRouting routing = auto,
      bool leavesOutDirect = false,
    }) => expect(
      router.webViewRefusalFor(
        Uri.parse(page),
        routing: routing,
        leavesOutDirect: leavesOutDirect,
      ),
      reason,
      reason: '$page, $routing',
    );

    given(heldBack: false);
    says(null, provider);
    // Being read, for the first time or again.
    given(complete: false);
    says(null, provider);

    given();
    says(unread, provider);
    says(unread, own, routing: never);
    // The page would need the node with every list read, too.
    says(null, own, routing: always);
    // Nothing the rule is about.
    says(null, 'exampleapp://signed-in');
    says(null, 'about:blank');

    // iOS leaves nothing out; Android the origin of a Direct only server.
    final letGo = router.holdDraft('https://chat.example', never);
    says(unread, own, routing: never);
    says(null, own, routing: never, leavesOutDirect: true);
    for (final other in [
      provider,
      'https://chat.example:8443/',
      'http://chat.example/',
    ]) {
      says(unread, other, leavesOutDirect: true);
    }
    letGo();
    says(unread, own, routing: never, leavesOutDirect: true);

    // Another server on the host needs the node, and the rule is by host.
    given(saved: const [(url: 'https://chat.example:8443', routing: always)]);
    says(null, own, routing: never);
    says(unread, provider);
    // Also for one saved there as Automatic.
    given(
      saved: const [
        (url: 'https://chat.example:8443', routing: always),
        (url: 'https://chat.example', routing: auto),
      ],
    );
    says(null, own);
    says(unread, provider);

    // Tailscale is on and not signed in: the tailnet needs it, others don't.
    given(config: on, status: needsLogin);
    says(null, tailnet);
    says(unread, provider);

    given(
      config: on,
      status: const TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: 43210,
        proxyUsername: 'u',
        proxyPassword: 'p',
        proxyTailnetUsername: 't',
      ),
    );
    says(null, provider);
  });
}
