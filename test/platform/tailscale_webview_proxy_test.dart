import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test("a page of a server set to Always gets a script for every frame", () {
    addTearDown(() => TailscaleRouter.instance.setServerOverrides(const []));
    final page = Uri.parse('https://ai.internal.lan/');
    TailscaleRouter.instance.setServerOverrides(const []);
    expect(tailscalePageScripts(page), isEmpty);
    TailscaleRouter.instance.setServerOverrides(const [
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ]);
    final script = tailscalePageScripts(page).single;
    expect(script.injectionTime, UserScriptInjectionTime.AT_DOCUMENT_START);
    expect(script.forMainFrameOnly, isFalse);
    expect(script.allowedOriginRules, {'*'});
  });

  // #1864: Android's web view sends localhost and link-local addresses
  // direct by its own implicit rules. Held back and refusing, no host is
  // known to go direct, those included: the rule removes them, and leaves
  // out only the hosts it names.
  group('the Android proxy settings built', () {
    const proxy = 'http://ts-proxy.localhost:1';
    // Built from the held-back state, refusing or through a ready node.
    test('held back: implicit rules off, only the named hosts bypass', () {
      final settings = androidProxySettings(
        proxyUrl: proxy,
        reverse: false,
        androidProxiedDomains: null,
        androidBypassedDomains: const ['direct.internal.lan'],
      );
      expect(settings.removeImplicitRules, isTrue);
      expect(settings.reverseBypassEnabled, isFalse);
      expect(settings.bypassRules, ['direct.internal.lan']);
    });

    test('a rule naming its hosts: implicit rules kept', () {
      final settings = androidProxySettings(
        proxyUrl: proxy,
        reverse: true,
        androidProxiedDomains: const ['ai.internal.lan'],
        androidBypassedDomains: const [],
      );
      expect(settings.removeImplicitRules, isNot(isTrue));
    });
  });

  group('the domains a web view rule names', () {
    TailscaleRouter routerWith({required bool ready, required bool held}) =>
        TailscaleRouter()
          ..updateState(
            config: const TailscaleConfig(enabled: true),
            status: ready
                ? const TailscaleStatus(
                    state: TailscaleConnectionState.connected,
                    backendState: 'Running',
                    proxyPort: 50000,
                    proxyUsername: 'u',
                    proxyTailnetUsername: 'u-tailnet',
                    proxyPassword: 'p',
                  )
                : const TailscaleStatus(
                    state: TailscaleConnectionState.needsLogin,
                  ),
          )
          ..setServerOverrides(const [
            (
              url: 'https://ai.internal.lan',
              routing: ServerTailscaleRouting.always,
            ),
          ], heldBack: held);

    bool dropsImplicitRules(TailscaleRouter router) {
      final rule = webViewRuleDomains(router);
      return androidProxySettings(
            proxyUrl: 'http://ts-proxy.localhost:1',
            reverse: rule.androidProxied != null,
            androidProxiedDomains: rule.androidProxied,
            androidBypassedDomains: rule.androidBypassed,
          ).removeImplicitRules ??
          false;
    }

    // #1860: a server set to Always is reached through the node or not at
    // all, by every web view, whatever a sign-in page beside it is set to.
    test('a Direct only sign-in page never takes a host from a server set to '
        'Always, on another port, by another account or under it', () {
      bool names(String domain, String host) =>
          TailscaleRouter.webViewDomainNames(domain, host);
      const page = 'https://nas.tail1234.ts.net';
      const direct = ServerTailscaleRouting.never;
      const always = ServerTailscaleRouting.always;
      for (final ready in [true, false]) {
        // Whether [host] stays with the node (or refused): iOS, Android.
        List<bool> kept(TailscaleRouter router, String host) {
          final rule = webViewRuleDomains(router);
          return [
            rule.match.any((it) => names(it, host)) &&
                !rule.excluded.any((it) => names(it, host)),
            // Android's rules name a bare host alone.
            rule.androidProxied!.any(
              (it) => it.startsWith('*.') ? names(it, host) : it == host,
            ),
          ];
        }

        for (final (name, saved, host) in [
          (
            'another port',
            [(url: '$page:8443', routing: always)],
            'nas.tail1234.ts.net',
          ),
          (
            'another account, itself Direct only',
            [(url: page, routing: direct), (url: page, routing: always)],
            'nas.tail1234.ts.net',
          ),
          (
            'a server under it',
            [(url: 'https://ai.nas.tail1234.ts.net', routing: always)],
            'ai.nas.tail1234.ts.net',
          ),
        ]) {
          final router = routerWith(ready: ready, held: false)
            ..setServerOverrides(saved);
          final letGo = router.holdDraft(page, direct);
          expect(kept(router, host), [true, true], reason: '$name, $ready');
          letGo();

          // Saved while the page is open, too.
          router
            ..setServerOverrides(const [])
            ..holdDraft(page, direct);
          expect(kept(router, 'nas.tail1234.ts.net'), [false, false]);
          router.setServerOverrides(saved);
          expect(kept(router, host), [true, true], reason: '$name, later');
        }
      }
    });

    for (final ready in [true, false]) {
      test('held back, node ${ready ? 'ready' : 'not ready'}: every host, '
          'none left out, localhost and link-local included', () {
        final router = routerWith(ready: ready, held: true);
        final rule = webViewRuleDomains(router);
        expect(dropsImplicitRules(router), isTrue);
        expect(rule.match, isEmpty);
        expect(rule.androidProxied, isNull);
        expect(rule.androidBypassed, isEmpty);
        expect(rule.excluded, isEmpty);
      });

      test('not held back, node ${ready ? 'ready' : 'not ready'}: the '
          "router's lists", () {
        final router = routerWith(ready: ready, held: false);
        final rule = webViewRuleDomains(router);
        expect(
          rule.match,
          ready ? router.webViewMatchDomains() : router.webViewRefusedDomains(),
        );
        expect(
          rule.androidProxied,
          ready
              ? router.webViewProxiedDomains()
              : router.webViewRefusedProxiedDomains(),
        );
        expect(rule.excluded, router.webViewExcludedDomains());
        expect(dropsImplicitRules(router), isFalse);
      });
    }
  });

  test('Android answers only a challenge from the name it gave the proxy', () {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: 54321,
          proxyUsername: 'u-session',
          proxyTailnetUsername: 'u-session-tailnet',
          proxyPassword: 'p-secret',
        ),
      );
    URLAuthenticationChallenge challenge(String host) =>
        URLAuthenticationChallenge(
          protectionSpace: URLProtectionSpace(
            host: host,
            port: 443,
            protocol: 'https',
            realm: 'conduit-tailscale',
          ),
        );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    // The challenge carries the page's port, not the proxy's.
    final answer = handleTailscaleWebViewProxyAuth(
      challenge(androidProxyHost),
      router: router,
    );
    expect(answer?.username, 'u-session');
    expect(answer?.password, 'p-secret');
    // The realm alone is not enough: any server a page reaches can name it,
    // another app's on loopback too, whatever page sent the web view there.
    for (final host in ['127.0.0.1', 'localhost', 'chat.example.com']) {
      expect(
        handleTailscaleWebViewProxyAuth(challenge(host), router: router),
        isNull,
        reason: host,
      );
    }
  });

  test(
    'a sync still running is followed only by the newest request, and '
    'applied answers once that one is, with whether its rule is in force',
    () async {
      final applied = <String>[];
      final gates = <String, Completer<bool>>{};
      final sync = WebViewProxySync<String>((state, _) {
        applied.add(state);
        return (gates[state] = Completer<bool>()).future;
      });

      sync.request('enabled');
      sync.request('stale');
      sync.request('disabled');
      expect(applied, ['enabled']);
      bool? inForce;
      unawaited(sync.applied.then((it) => inForce = it));

      gates['enabled']!.complete(true);
      await pumpEventQueue();
      expect(applied, ['enabled', 'disabled']);
      expect(inForce, isNull);

      gates['disabled']!.complete(false);
      await pumpEventQueue();
      expect(inForce, isFalse);
      sync.request('again');
      expect(applied, ['enabled', 'disabled', 'again']);
      gates['again']!.complete(true);
      await pumpEventQueue();
      expect(await sync.applied, isTrue);
    },
  );

  test('an apply that never settles is given up after the node wait: the '
      'newer request runs, and one that stalls alone is tried once more', () {
    fakeAsync((time) {
      final applied = <String>[];
      final sync = WebViewProxySync<String>((state, _) {
        applied.add(state);
        return state.startsWith('stuck')
            ? Completer<bool>().future
            : Future.value(true);
      });

      sync.request('stuck draft');
      sync.request('draft let go');
      bool? inForce;
      unawaited(sync.applied.then((it) => inForce = it));
      time.elapse(kTailscaleNodeWait);
      expect(applied, ['stuck draft', 'draft let go']);
      expect(inForce, isTrue);

      applied.clear();
      sync.request('stuck replacement');
      inForce = null;
      unawaited(sync.applied.then((it) => inForce = it));
      time.elapse(kTailscaleNodeWait);
      expect(applied, ['stuck replacement', 'stuck replacement']);
      expect(inForce, isNull);
      time.elapse(kTailscaleNodeWait);
      expect(applied, hasLength(2), reason: 'tried once more, not for ever');
      expect(inForce, isFalse);
    });
  });

  group('after slow, given-up and newer applies, the platform holds the '
      'newest rule and applied says whether it is in force', () {
    // Each platform call reads its rule, waits on the platform (as Android
    // asks what it supports), then writes if it still may.
    final cases = <String, void Function(_Platform, FakeAsync)>{
      'slow but alone': (p, time) {
        p.sync.request('on');
        time.elapse(kTailscaleNodeWait ~/ 2);
        p.settle(0);
      },
      'slow, then a newer one': (p, time) {
        p.sync.request('on');
        p.sync.request('off');
        time.elapse(kTailscaleNodeWait ~/ 2);
        p.settle(0);
        p.settle(1);
      },
      'given up on, then resumes with nothing newer': (p, time) {
        p.sync.request('on');
        time.elapse(kTailscaleNodeWait);
        p.settle(0);
        p.settle(1);
      },
      'given up on, a newer one runs, then the old one resumes': (p, time) {
        p.sync.request('on');
        p.sync.request('off');
        time.elapse(kTailscaleNodeWait);
        p.settle(1);
        p.settle(0);
      },
      'given up on twice, then both resume': (p, time) {
        p.sync.request('on');
        time.elapse(kTailscaleNodeWait * 2);
        expect(p.calls, ['on', 'on'], reason: 'tried once more, not for ever');
        p.settle(1);
        p.settle(0);
      },
    };
    for (final MapEntry(key: name, value: run) in cases.entries) {
      test(name, () {
        fakeAsync((time) {
          final platform = _Platform(time);
          run(platform, time);
          time.flushMicrotasks();
          final newest = platform.calls.last;
          expect(platform.written, newest);
          bool? inForce;
          unawaited(platform.sync.applied.then((it) => inForce = it));
          time.flushMicrotasks();
          expect(inForce, isTrue);
        });
      });
    }
  });

  // #1863: right after a cold start the rule refuses every host while a
  // saved list may hold an Always server, and doesn't know yet whether
  // inbuilt Tailscale is on, so the tailnet's names went direct.
  test('an embed waits for the servers and the switch to be read, then for '
      'the rule made with them, and sets no rule again after', () {
    fakeAsync((time) {
      const status = TailscaleStatus(
        state: TailscaleConnectionState.connecting,
      );
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: status,
          configLoaded: false,
        )
        ..setServerOverrides(const [], complete: false, heldBack: true);
      final rules = <List<String>>[];
      final applying = <Completer<bool>>[];
      final sync = WebViewProxySync<TailscaleRouter>((router, _) {
        rules.add(webViewRuleDomains(router).match);
        return (applying..add(Completer<bool>())).last.future;
      });
      TailscaleWebViewGate.debugEmbedRule = (
        router: router,
        sync: sync,
        takes: Future.value(WebViewRules.someHosts),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
      bool? ready;
      unawaited(TailscaleWebViewGate.embedReady().then((it) => ready = it));

      router.setServerOverrides(const [
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ]);
      applying.single.complete(true);
      time.flushMicrotasks();
      expect(ready, isNull);
      expect(rules, hasLength(1));

      router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: status,
      );
      time.flushMicrotasks();
      expect(ready, isNull);
      expect(rules, hasLength(2));
      expect(rules.last, containsAll(['*.ts.net', 'ai.internal.lan']));

      applying.last.complete(true);
      time.flushMicrotasks();
      expect(ready, isTrue);

      ready = null;
      unawaited(TailscaleWebViewGate.embedReady().then((it) => ready = it));
      time.flushMicrotasks();
      expect(ready, isTrue);
      expect(rules, hasLength(2));
    });
  });

  test('an embed of a page the rule covers stays shut where no rule can be '
      'set, as on iOS 16', () async {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      )
      ..setServerOverrides(const [
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ]);
    TailscaleWebViewGate.debugEmbedRule = (
      router: router,
      sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
      takes: Future.value(WebViewRules.none),
    );
    addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
    expect(
      await TailscaleWebViewGate.embedReady(
        Uri.parse('https://ai.internal.lan/app'),
      ),
      isFalse,
    );
    expect(
      await TailscaleWebViewGate.embedReady(Uri.parse('https://example.com/')),
      isTrue,
    );
    // An address it can't tell a server from is no yes.
    for (final unread in ['', '//ai.internal.lan/app', 'ai.internal.lan']) {
      expect(await TailscaleWebViewGate.embedReady(Uri.parse(unread)), isFalse);
    }
    expect(await TailscaleWebViewGate.embedReady(), isTrue);
  });

  group('an embed', () {
    const always = [
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ];

    /// A router with the servers and the switch read, and the rules made from
    /// it by a system that takes them or not.
    (TailscaleRouter, List<List<String>>) embeds({
      bool takesRules = true,
      WebViewRules? takes,
      Future<bool?> Function()? apply,
    }) {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
      final rules = <List<String>>[];
      TailscaleWebViewGate.debugEmbedRule = (
        router: router,
        sync: WebViewProxySync<TailscaleRouter>((router, _) async {
          rules.add(webViewRuleDomains(router).match);
          return apply?.call() ?? takesRules;
        }),
        takes: Future.value(
          takes ?? (takesRules ? WebViewRules.someHosts : WebViewRules.none),
        ),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
      return (router, rules);
    }

    bool? Function() ask(FakeAsync time, [String? page]) {
      bool? ready;
      final uri = page == null ? null : Uri.parse(page);
      unawaited(TailscaleWebViewGate.embedReady(uri).then((it) => ready = it));
      time.flushMicrotasks();
      return () => ready;
    }

    test('does not take an older rule for the one of what is saved now', () {
      fakeAsync((time) {
        final (router, rules) = embeds();
        expect(ask(time)(), isTrue);
        expect(rules, [isEmpty]);

        // Changed, and nothing has asked for its rule yet.
        router.setServerOverrides(always);
        expect(ask(time)(), isTrue);
        expect(rules, [
          isEmpty,
          ['ai.internal.lan'],
        ]);
      });
    });

    test('takes a switch it could not read for on', () {
      for (final takesRules in [true, false]) {
        fakeAsync((time) {
          final (router, rules) = embeds(takesRules: takesRules);
          router.updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
            configLoaded: false,
          );
          final pages = {
            for (final page in [
              'https://nas.tail1234.ts.net/',
              'https://100.64.1.5/',
              'https://example.com/',
            ])
              page: ask(time, page),
          };
          time.elapse(kTailscaleNodeWait);
          expect(rules, everyElement(contains('*.ts.net')));
          expect(pages.values.map((ready) => ready()), [
            takesRules,
            takesRules,
            true,
          ]);
        });
      }
    });

    test('keeps a page of its own shut when a rule its web view can take '
        'was not set', () {
      const connected = TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: 41234,
        proxyUsername: 'conduit',
        proxyPassword: 'invented',
        proxyTailnetUsername: 'conduit-tailnet',
      );
      for (final (takes, status, heldBack, mayLoad) in [
        // Connected, a rule for every host goes through the node.
        (WebViewRules.everyHost, connected, false, false),
        // Not connected, it would refuse every site: never set.
        (WebViewRules.everyHost, const TailscaleStatus(), false, true),
        // Any server may be set to Always: every host is refused.
        (WebViewRules.everyHost, const TailscaleStatus(), true, false),
        (WebViewRules.none, connected, false, true),
        (WebViewRules.someHosts, const TailscaleStatus(), false, false),
      ]) {
        fakeAsync((time) {
          final (router, _) = embeds(takes: takes, apply: () async => false);
          router
            ..updateState(
              config: TailscaleConfig(enabled: status == connected),
              status: status,
            )
            ..setServerOverrides(always, heldBack: heldBack);
          final own = ask(time);
          time.elapse(kTailscaleNodeWait);
          expect(own(), mayLoad, reason: '$takes, held back $heldBack');
        });
      }
    });

    test('needs no rule where none was ever set and no server asks for '
        'one', () {
      for (final apply in [
        () async => false,
        () => Completer<bool>().future,
      ]) {
        fakeAsync((time) {
          embeds(takes: WebViewRules.everyHost, apply: apply);
          expect(ask(time)(), isTrue);
          time.elapse(kTailscaleNodeWait * 2);
        });
      }
    });

    group('right after a start, when the switch is read as off,', () {
      /// Whether an embed opens when [first] answers the rule the app asks for
      /// before it knows the switch, [late] only once the switch is read, and
      /// [then] answers each one after it, which takes a rule back.
      bool? opens(
        Future<bool?> Function() first,
        Future<bool?> Function() then, {
        bool late = false,
        WebViewRules takes = WebViewRules.everyHost,
      }) => fakeAsync((time) {
        final answers = [first, then];
        final held = Completer<void>();
        final (router, rules) = embeds(
          takes: takes,
          apply: () async {
            final answer = answers.length > 1
                ? answers.removeAt(0)
                : answers.single;
            if (late && answers.length == 1 && !held.isCompleted) {
              await held.future;
            }
            return answer();
          },
        );
        router.updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
          configLoaded: false,
        );
        final sync = TailscaleWebViewGate.debugEmbedRule!.sync..request(router);
        time.flushMicrotasks();
        expect(rules.single, contains('*.ts.net'));
        router.updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
        sync.request(router);
        held.complete();
        time.flushMicrotasks();
        final own = ask(time);
        time.elapse(kTailscaleNodeWait * 3);
        return own();
      });

      Future<bool?> yes() async => true;
      Future<bool?> no() async => false;
      Future<bool?> unknown() async => null;
      Future<bool?> never() => Completer<bool>().future;

      test('a rule that was refused holds nothing shut', () {
        for (final then in [no, unknown, never]) {
          for (final late in [false, true]) {
            expect(opens(no, then, late: late), isTrue, reason: '$late');
          }
        }
      });

      test('one that is refused while an embed waits for it holds nothing '
          'shut', () {
        for (final (first, mayLoad) in [(false, true), (null, false)]) {
          for (final then in [no, unknown, never]) {
            fakeAsync((time) {
              final refusal = Completer<bool?>();
              final answers = [() => refusal.future, then];
              final (router, rules) = embeds(
                takes: WebViewRules.everyHost,
                apply: () => answers.length > 1
                    ? answers.removeAt(0)()
                    : answers.single(),
              );
              void read({required bool switchRead}) => router.updateState(
                config: const TailscaleConfig(),
                status: const TailscaleStatus(),
                configLoaded: switchRead,
              );
              read(switchRead: false);
              final own = ask(time);
              expect(rules, hasLength(1));
              read(switchRead: true);
              time.flushMicrotasks();
              expect(own(), isNull);
              refusal.complete(first);
              time.elapse(kTailscaleNodeWait * 3);
              expect(own(), mayLoad, reason: 'first answered $first');
            });
          }
        }
      });

      test('one that was set, or may be, does until it is taken back', () {
        for (final first in [yes, unknown, never]) {
          expect(opens(first, no), isFalse);
          expect(opens(first, yes), isTrue);
        }
      });
    });

    test('stays shut while an earlier rule may still be in force, until it '
        'is known to be gone', () {
      fakeAsync((time) {
        var works = true;
        final (router, _) = embeds(apply: () async => works);
        router.setServerOverrides(always);
        expect(ask(time)(), isTrue);

        works = false;
        // Another rule that is refused leaves the one before it.
        router.setServerOverrides(const [
          (
            url: 'https://nas.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        expect(ask(time)(), isFalse);
        router.setServerOverrides(const []);
        expect(ask(time)(), isFalse);

        works = true;
        expect(ask(time)(), isTrue);
        works = false;
        expect(ask(time)(), isTrue);
      });
    });

    test('waits for a list that failed to read and is read again', () {
      fakeAsync((time) {
        final (router, rules) = embeds();
        router.setServerOverrides(const [], heldBack: true);
        final ready = ask(time, 'https://example.com/');
        time.elapse(kTailscaleNodeWait ~/ 2);
        expect(ready(), isNull);
        router.setServerOverrides(always);
        time.flushMicrotasks();
        expect(ready(), isTrue);
        expect(rules.last, ['ai.internal.lan']);

        // Never read: it loads under the rule that refuses every host.
        router.setServerOverrides(const [], heldBack: true);
        final late = ask(time, 'https://example.com/');
        time.elapse(kTailscaleNodeWait);
        expect(late(), isTrue);
      });
    });

    test('waits no longer than the node wait, whatever stays unread or '
        'unanswered', () {
      for (final (takesRules, apply) in [
        (true, null),
        (false, null),
        (true, () => Completer<bool>().future),
      ]) {
        fakeAsync((time) {
          final (router, _) = embeds(takesRules: takesRules, apply: apply);
          router
            ..updateState(
              config: const TailscaleConfig(),
              status: const TailscaleStatus(),
              configLoaded: false,
            )
            ..setServerOverrides(const [], heldBack: true);
          final own = ask(time);
          final page = ask(time, 'https://example.com/');
          time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
          expect((own(), page()), (null, null));
          time.elapse(const Duration(milliseconds: 1));
          // Under the rule that refuses every host, or, of the app's own,
          // where no rule could ever keep it from one.
          final reason = 'takesRules $takesRules, answers ${apply == null}';
          expect(own(), apply == null, reason: 'own page, $reason');
          expect(page(), takesRules && apply == null, reason: reason);
        });
      }
    });

    test('loads a page that needs no rule once the wait is over, though the '
        'servers are still being read', () {
      fakeAsync((time) {
        final (router, _) = embeds(takesRules: false);
        router.setServerOverrides(const [], complete: false);
        final page = ask(time, 'https://example.com/');
        time.elapse(kTailscaleNodeWait);
        expect(page(), isTrue);
      });
    });

    test('of the app\'s own stays shut while a system that takes rules has '
        'none in force, and asks again for one that failed', () {
      fakeAsync((time) {
        var fails = true;
        final (router, rules) = embeds(apply: () async => !fails);
        router.setServerOverrides(always);
        expect(ask(time)(), isFalse);
        final asked = rules.length;
        fails = false;
        expect(ask(time)(), isTrue);
        expect(rules, hasLength(asked + 1));
      });
    });
  });

  group('a sign-in page gate', () {
    // Which list, address and node count is the router's own test
    // (tailscale_router_drafts_test.dart).
    test('asks about an unread saved-server list with the routing its own '
        'host has', () {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final own = Uri.parse('https://chat.example/login');
      final other = Uri.parse('https://idp.example.org/');
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides(const [], heldBack: true);
      for (final (platform, routing, notReady, failed, stopped) in [
        (TargetPlatform.iOS, ServerTailscaleRouting.auto, true, true, true),
        (TargetPlatform.iOS, ServerTailscaleRouting.never, true, true, true),
        // Android's rule leaves it out, where one is in force: what failed to
        // load under it did for a reason of its own.
        (
          TargetPlatform.android,
          ServerTailscaleRouting.never,
          true,
          false,
          true,
        ),
        (
          TargetPlatform.iOS,
          ServerTailscaleRouting.always,
          false,
          false,
          false,
        ),
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        final gate = TailscaleWebViewGate(
          'https://chat.example',
          routing,
          router: router,
          sync: WebViewProxySync<TailscaleRouter>((_, _) async => true),
        );
        expect(
          [
            gate.serversUnread(),
            gate.serversUnread(at: own),
            gate.serversUnread(stopped: own),
            gate.serversUnread(at: other),
          ],
          [notReady, failed, stopped, true],
          reason: '$platform, $routing',
        );
        gate.dispose();
      }
    });

    const draft = 'https://draft.internal.lan';
    TailscaleRouter loading() => TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      )
      ..setServerOverrides(const [], complete: false);

    test('holds its server, waits for the saved servers, then for the rule '
        'made with both, and lets its server go when closed', () {
      fakeAsync((time) {
        final router = loading();
        final rules = <List<String>>[];
        final applying = <Completer<bool>>[];
        final sync = WebViewProxySync<TailscaleRouter>((router, _) {
          rules.add(router.webViewRefusedDomains());
          return (applying..add(Completer<bool>())).last.future;
        });
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: sync,
        );
        bool? ready;
        unawaited(gate.ready().then((it) => ready = it));

        expect(router.webViewRefusedDomains(), contains('draft.internal.lan'));
        time.elapse(const Duration(seconds: 1));
        expect(rules, isEmpty);
        expect(ready, isNull);

        router.setServerOverrides([
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        time.flushMicrotasks();
        expect(rules, hasLength(1));
        expect(
          rules.single,
          containsAll(['draft.internal.lan', 'ai.internal.lan']),
        );
        expect(ready, isNull);

        applying.single.complete(true);
        time.flushMicrotasks();
        expect(ready, isTrue);

        // Closed: the server is let go, and the rule is made again without
        // it.
        gate.dispose();
        expect(rules, hasLength(2));
        expect(rules.last, isNot(contains('draft.internal.lan')));
        applying.last.complete(true);
      });
    });

    test('opens on the servers known once the node wait has passed', () {
      fakeAsync((time) {
        final router = loading();
        var applied = 0;
        final sync = WebViewProxySync<TailscaleRouter>((_, _) async {
          applied++;
          return true;
        });
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: sync,
        );
        bool? ready;
        unawaited(gate.ready().then((it) => ready = it));

        time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
        expect(ready, isNull);
        time.elapse(const Duration(milliseconds: 1));
        expect(applied, 1);
        expect(ready, isTrue);
        gate.dispose();
      });
    });

    test('stays shut when the rule its page needs is not in force; a page '
        'that needs no rule opens anyway', () {
      fakeAsync((time) {
        // Another server on this host is set to Always: the rule covers the
        // host, even for a page whose own server is Direct only.
        final router = loading()
          ..setServerOverrides([
            (
              url: 'https://ai.internal.lan:8443',
              routing: ServerTailscaleRouting.always,
            ),
          ]);
        final sync = WebViewProxySync<TailscaleRouter>((_, _) async => false);
        final answers = <String, bool>{};
        for (final (url, routing) in [
          (draft, ServerTailscaleRouting.always),
          ('https://nas.tail1234.ts.net', ServerTailscaleRouting.auto),
          ('https://ai.internal.lan', ServerTailscaleRouting.never),
          ('https://new.tail1234.ts.net', ServerTailscaleRouting.never),
          ('https://chat.example.com', ServerTailscaleRouting.auto),
        ]) {
          final gate = TailscaleWebViewGate(
            url,
            routing,
            router: router,
            sync: sync,
          );
          gate.ready().then((it) => answers[url] = it);
          time.flushMicrotasks();
          gate.dispose();
          time.flushMicrotasks();
        }
        expect(answers, {
          draft: false,
          'https://nas.tail1234.ts.net': false,
          'https://ai.internal.lan': false,
          'https://new.tail1234.ts.net': true,
          'https://chat.example.com': true,
        });

        // Asked again, as a page's Retry does, once the rule takes: the
        // same gate opens, holding its server once.
        var inForce = false;
        final retrying = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: WebViewProxySync<TailscaleRouter>((_, _) async => inForce),
        );
        final tries = <bool>[];
        retrying.ready().then(tries.add);
        time.flushMicrotasks();
        inForce = true;
        retrying.ready().then(tries.add);
        time.flushMicrotasks();
        expect(tries, [false, true]);
        retrying.dispose();
        expect(
          router.webViewRefusedDomains(),
          isNot(contains('draft.internal.lan')),
        );
      });
    });

    // #1864: a saved-server list that may hold a server set to Always is
    // unread, so no host is known to go direct: every page needs the rule,
    // a draft set to Direct only included (with no rule in force, it could
    // go on to any host). Only Android's rule leaves that draft's host out,
    // as that host alone.
    test('held back, every page needs the rule; only Android leaves a '
        'Direct only draft\'s own host out', () {
      fakeAsync((time) {
        final router = loading()..setServerOverrides(const [], heldBack: true);
        final answers = <String, bool>{};
        for (final (url, routing) in [
          ('https://direct.internal.lan', ServerTailscaleRouting.never),
          ('https://auto.internal.lan', ServerTailscaleRouting.auto),
        ]) {
          final gate = TailscaleWebViewGate(
            url,
            routing,
            router: router,
            sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
          );
          gate.ready().then((it) => answers[url] = it);
          time.flushMicrotasks();
          if (routing == ServerTailscaleRouting.never) {
            final rule = webViewRuleDomains(router);
            expect(rule.androidBypassed, [
              'https://direct.internal.lan:443',
              'wss://direct.internal.lan:443',
            ]);
            expect(rule.excluded, isEmpty);
          }
          gate.dispose();
          time.flushMicrotasks();
        }
        expect(answers, {
          'https://direct.internal.lan': false,
          'https://auto.internal.lan': false,
        });
        expect(webViewRuleDomains(router).androidBypassed, isEmpty);
      });
    });

    test('stops waiting for a rule the platform never acknowledges', () {
      fakeAsync((time) {
        final router = loading()..setServerOverrides(const []);
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: WebViewProxySync<TailscaleRouter>(
            (_, _) => Completer<bool>().future,
          ),
        );
        bool? ready;
        unawaited(gate.ready().then((it) => ready = it));
        time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
        expect(ready, isNull);
        time.elapse(const Duration(milliseconds: 1));
        expect(ready, isFalse);
        gate.dispose();
      });
    });

    NavigationAction going(String url, {bool frame = false}) =>
        NavigationAction(
          request: URLRequest(url: WebUri(url)),
          isForMainFrame: !frame,
        );

    /// What `stops` answers for [url], null while it waits, and the hosts the
    /// page was told of.
    (bool? Function(), List<String>) stopping(
      FakeAsync time,
      TailscaleWebViewGate gate,
      String url, {
      bool frame = false,
    }) {
      final l10n = lookupAppLocalizations(const Locale('en'));
      bool? stopped;
      final told = <String>[];
      unawaited(
        gate
            .stops(going(url, frame: frame), (why) {
              final host = Uri.parse(url).host;
              final words = why(l10n);
              told.add(words == l10n.signInNeedsTailscale(host) ? host : words);
            })
            .then((it) => stopped = it),
      );
      time.flushMicrotasks();
      return (() => stopped, told);
    }

    TailscaleRouter withAlways() => loading()
      ..setServerOverrides(const [
        (
          url: 'https://ai.internal.lan:8443',
          routing: ServerTailscaleRouting.always,
        ),
      ]);

    // #2143: iOS 16, and an Android web view before 89 while the node is not
    // ready, take no rule: a redirect would go over the ordinary network.
    test('stops a later address that needs a rule not in force, and tells '
        'only the page itself', () {
      for (final inForce in [false, true]) {
        for (final (url, needsRule) in [
          ('https://ai.internal.lan/login', true),
          // Always is by server, the rule by host.
          ('http://ai.internal.lan/', true),
          ('https://nas.tail1234.ts.net/', true),
          ('https://100.64.1.5/', true),
          ('https://idp.example.org/authorize?next=ai.internal.lan', false),
          // The page's own host keeps the page's own routing.
          ('https://own.tail1234.ts.net/callback', false),
          ('conduit://ai.internal.lan/callback', false),
          ('about:blank', false),
        ]) {
          for (final frame in [false, true]) {
            fakeAsync((time) {
              final gate = TailscaleWebViewGate(
                'https://own.tail1234.ts.net',
                ServerTailscaleRouting.never,
                router: withAlways(),
                sync: WebViewProxySync<TailscaleRouter>(
                  (_, _) async => inForce,
                ),
              );
              final (stopped, told) = stopping(time, gate, url, frame: frame);
              final stops = needsRule && !inForce;
              final reason = '$url, frame $frame, in force $inForce';
              expect(stopped(), stops, reason: reason);
              expect(told, [
                if (stops && !frame) Uri.parse(url).host,
              ], reason: reason);
              gate.dispose();
              time.flushMicrotasks();
            });
          }
        }
      }
    });

    // An iOS rule for a host names the hosts under it too, Android's does not:
    // no more is stopped than the rule would have covered.
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      test('covers what the rule would on ${platform.name}', () {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final iOS = platform == TargetPlatform.iOS;
        for (final (url, stops) in [
          ('https://ai.internal.lan/', true),
          ('https://AI.internal.lan./', true),
          ('https://login.ai.internal.lan/', iOS),
          ('https://xai.internal.lan/', false),
          ('https://nas.tail1234.ts.net/', true),
          ('https://[fd7a:115c:a1e0::5]/', true),
        ]) {
          fakeAsync((time) {
            final gate = TailscaleWebViewGate(
              'https://own.example.com',
              ServerTailscaleRouting.auto,
              router: withAlways(),
              sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
            );
            expect(stopping(time, gate, url).$1(), stops, reason: url);
            gate.dispose();
            time.flushMicrotasks();
          });
        }
      });
    }

    // Until the switch is read, or while the node is not ready, Android's rule
    // also names the tailnet's address ranges, and wildcards with a Direct
    // only server cut out of them.
    test('covers on Android what a rule with ranges and cut wildcards would, '
        'switch read or not', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      for (final read in [true, false]) {
        for (final (url, stops) in [
          ('https://pi.tail1234.ts.net/', true),
          ('https://app.nas.tail1234.ts.net/', true),
          ('https://nas.tail1234.ts.net/', false),
          ('https://100.101.102.103/', true),
          ('https://100.64.0.9/', false),
          ('https://[fd7a:115c:a1e0::5]/', true),
          ('https://101.1.1.1/', false),
          ('https://example.org/', false),
        ]) {
          fakeAsync((time) {
            final router = read ? loading() : TailscaleRouter();
            router.setServerOverrides(const [
              (
                url: 'https://nas.tail1234.ts.net',
                routing: ServerTailscaleRouting.never,
              ),
              (
                url: 'https://100.64.0.9',
                routing: ServerTailscaleRouting.never,
              ),
            ]);
            final gate = TailscaleWebViewGate(
              'https://own.example.com',
              ServerTailscaleRouting.auto,
              router: router,
              sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
            );
            expect(
              stopping(time, gate, url).$1(),
              stops,
              reason: '$url, switch read $read',
            );
            gate.dispose();
            time.flushMicrotasks();
          });
        }
      }
    });

    test('its own server set to Always is stopped too once no rule is in '
        'force, and every host while the servers are held back', () {
      fakeAsync((time) {
        final router = loading()..setServerOverrides(const []);
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
        );
        expect(stopping(time, gate, '$draft/callback').$1(), isTrue);
        expect(stopping(time, gate, 'https://example.org/').$1(), isFalse);
        router.setServerOverrides(const [], heldBack: true);
        expect(stopping(time, gate, 'https://example.org/').$1(), isTrue);
        gate.dispose();
        time.flushMicrotasks();
      });
    });

    test('asks for the rule again when it is not the one of what is saved '
        'now, waits for it, and leaves one in force alone', () {
      fakeAsync((time) {
        final router = loading()..setServerOverrides(const []);
        final applying = <Completer<bool>>[];
        final gate = TailscaleWebViewGate(
          'https://chat.example.com',
          ServerTailscaleRouting.auto,
          router: router,
          sync: WebViewProxySync<TailscaleRouter>(
            (_, _) => (applying..add(Completer<bool>())).last.future,
          ),
        );
        unawaited(gate.ready());
        time.flushMicrotasks();
        applying.single.complete(true);
        time.flushMicrotasks();

        // A server set to Always meanwhile.
        router.setServerOverrides(const [
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        const later = 'https://ai.internal.lan/';
        final (stopped, told) = stopping(time, gate, later);
        expect(stopped(), isNull);
        expect(applying, hasLength(2));
        applying.last.complete(true);
        time.flushMicrotasks();
        expect(stopped(), isFalse);
        expect(told, isEmpty);

        expect(stopping(time, gate, later).$1(), isFalse);
        expect(applying, hasLength(2));

        // One the platform never acknowledges is not waited on for ever.
        router.setServerOverrides(const [
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
          (
            url: 'https://other.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        final (late, toldLate) = stopping(time, gate, later);
        time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
        expect(late(), isNull);
        time.elapse(const Duration(milliseconds: 1));
        expect(late(), isTrue);
        expect(toldLate, ['ai.internal.lan']);
        gate.dispose();
      });
    });

    test('where web views have no proxy, opens at once and holds nothing', () {
      fakeAsync((time) {
        final router = loading();
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
        );
        bool? ready;
        unawaited(gate.ready().then((it) => ready = it));
        time.flushMicrotasks();

        expect(ready, isTrue);
        expect(
          router.webViewRefusedDomains(),
          isNot(contains('draft.internal.lan')),
        );
        expect(stopping(time, gate, '$draft/next').$1(), isFalse);
        gate.dispose();
      });
    });
  });
}

/// A platform whose calls each wait until [settle]d.
final class _Platform {
  _Platform(this._time) {
    sync = WebViewProxySync<String>((state, current) async {
      final gate = Completer<void>();
      calls.add(state);
      gates.add(gate);
      await gate.future;
      if (!current()) return false;
      written = state;
      return true;
    });
  }

  final FakeAsync _time;
  late final WebViewProxySync<String> sync;
  final calls = <String>[];
  final gates = <Completer<void>>[];
  String? written;

  void settle(int call) {
    gates[call].complete();
    _time.flushMicrotasks();
  }
}
