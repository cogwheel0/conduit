/// A read a host's providers made while Tailscale refused it (#1860): not
/// retried, since nothing changes until the router would let its request
/// go, and read again as soon as it would, whatever changed. The phone's
/// container takes [retryUnlessTailscaleRefused]; the daemon's has a rule of
/// its own.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/model_list_unreadable.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = 'https://ai.internal.lan';
const _other = 'https://other.internal.lan';
const _tailnet = 'https://100.101.102.103';

const _on = TailscaleConfig(enabled: true);
const _signedOut = TailscaleStatus(state: TailscaleConnectionState.needsLogin);
const _connected = TailscaleStatus(
  state: TailscaleConnectionState.connected,
  proxyPort: 54321,
  proxyUsername: 'u-session',
  proxyTailnetUsername: 'u-session-tailnet',
  proxyPassword: 'p-secret',
);

final class _Address extends Notifier<String> {
  @override
  String build() => _server;

  void go(String url) => state = url;
}

/// A container whose reads go through [router], as a host's do.
final class _Bench {
  _Bench(this.router) {
    container = ProviderContainer(
      observers: [reads],
      retry: retryUnlessTailscaleRefused,
    );
    reads.readAgainIn(container);
    addTearDown(container.dispose);
  }

  final TailscaleRouter router;
  late final reads = TailscaleRefusedReads(router: router);
  late final ProviderContainer container;
  final address = NotifierProvider<_Address, String>(_Address.new);
  final Map<String, int> builds = {};

  /// A read of [address], counted, that fails as its request does; its
  /// failure reported only once [gate] opens, when there is one.
  FutureProvider<String> read({Future<void>? gate}) {
    final provider = FutureProvider<String>((ref) async {
      final url = ref.watch(address);
      builds[url] = (builds[url] ?? 0) + 1;
      Object? refusal;
      try {
        router.findProxyForUri(Uri.parse('$url/api/models'));
      } on TailscaleRouteRefused catch (error) {
        refusal = error;
      }
      if (gate != null) await gate;
      if (refusal != null) throw refusal;
      return url;
    });
    container.listen(provider, (_, _) {});
    return provider;
  }
}

void main() {
  const refused = TailscaleRouteRefused(
    TailscaleRefusalReason.needsLogin,
    always: true,
  );

  test('a refusal is not retried; anything else is as Riverpod retries it', () {
    check(retryUnlessTailscaleRefused(0, refused)).isNull();
    check(retryUnlessTailscaleRefused(0, StateError('kept'))).isNull();
    check(
      retryUnlessTailscaleRefused(0, const ModelListUnreadable('a page')),
    ).isNull();
    check(retryUnlessTailscaleRefused(0, const FormatException('a page')))
        .isNotNull();
    check(retryUnlessTailscaleRefused(0, Exception('offline')))
        .equals(ProviderContainer.defaultRetry(0, Exception('offline')));
  });

  group('a refused read is read again as soon as its request would go', () {
    late TailscaleRouter router;
    late _Bench bench;

    void saved(String url, ServerTailscaleRouting routing) =>
        router.setServerOverrides([(url: url, routing: routing)]);

    setUp(() {
      router = TailscaleRouter()..updateState(config: _on, status: _signedOut);
      bench = _Bench(router);
    });

    Future<FutureProvider<String>> refusedRead({Future<void>? gate}) async {
      final provider = bench.read(gate: gate);
      await pumpEventQueue();
      return provider;
    }

    final lettingGo = <String, void Function()>{
      'Tailscale connects': () =>
          router.updateState(config: _on, status: _connected),
      'its routing changes to Automatic': () =>
          saved(_server, ServerTailscaleRouting.auto),
      'its routing changes to Direct only': () =>
          saved(_server, ServerTailscaleRouting.never),
      'the server is removed': () => router.setServerOverrides([]),
    };
    for (final MapEntry(key: change, value: apply) in lettingGo.entries) {
      test('when $change', () async {
        saved(_server, ServerTailscaleRouting.always);
        final provider = await refusedRead();
        check(bench.container.read(provider).hasError).isTrue();

        apply();
        await pumpEventQueue();

        check(bench.builds[_server]).equals(2);
        check(bench.container.read(provider).value).equals(_server);
      });
    }

    test('when the built-in switch goes off, for a tailnet address set to '
        'Automatic', () async {
      bench.container.read(bench.address.notifier).go(_tailnet);
      final provider = await refusedRead();
      check(bench.container.read(provider).hasError).isTrue();

      router.updateState(config: const TailscaleConfig(), status: _signedOut);
      await pumpEventQueue();

      check(bench.builds[_tailnet]).equals(2);
      check(bench.container.read(provider).value).equals(_tailnet);
    });

    test('when the saved servers finish loading', () async {
      router.setServerOverrides([], complete: false);
      final provider = await refusedRead();
      check(bench.container.read(provider).hasError).isTrue();

      router.setServerOverrides([]);
      await pumpEventQueue();

      check(bench.builds[_server]).equals(2);
      check(bench.container.read(provider).value).equals(_server);
    });

    test('not while every change still refuses it', () async {
      saved(_server, ServerTailscaleRouting.always);
      await refusedRead();

      router
        ..updateState(
          config: _on,
          status: const TailscaleStatus(
            state: TailscaleConnectionState.starting,
          ),
        )
        ..setServerOverrides([
          (url: _server, routing: ServerTailscaleRouting.always),
          (url: _other, routing: ServerTailscaleRouting.auto),
        ]);
      await pumpEventQueue();

      check(bench.builds[_server]).equals(1);
    });

    test('not once it read something else by itself', () async {
      saved(_server, ServerTailscaleRouting.always);
      final provider = await refusedRead();
      // Its own dependency moves it to another server, which answers.
      bench.container.read(bench.address.notifier).go(_other);
      await pumpEventQueue();
      check(bench.container.read(provider).value).equals(_other);

      // What would have let the first request go is nothing to it now.
      router.setServerOverrides([]);
      await pumpEventQueue();

      check(bench.builds).deepEquals({_server: 1, _other: 1});
    });

    test('when a saved server whose client named Always is set to '
        'Automatic', () async {
      // A saved server's client names its own routing, as the app's do.
      ServerTailscaleRouting saved = ServerTailscaleRouting.always;
      router.setServerOverrides([(url: _server, routing: saved)]);
      var builds = 0;
      final provider = FutureProvider<String>((ref) async {
        builds++;
        router.findProxyForUri(
          Uri.parse('$_server/api/models'),
          explicitOverride: saved,
        );
        return _server;
      });
      bench.container.listen(provider, (_, _) {});
      await pumpEventQueue();
      check(bench.container.read(provider).hasError).isTrue();

      saved = ServerTailscaleRouting.auto;
      router.setServerOverrides([(url: _server, routing: saved)]);
      await pumpEventQueue();

      check(builds).equals(2);
      check(bench.container.read(provider).value).equals(_server);
    });

    test(
      'once per change, when its client still names the old Always',
      () async {
        router.setServerOverrides([
          (url: _server, routing: ServerTailscaleRouting.always),
        ]);
        var builds = 0;
        final provider = FutureProvider<String>((ref) async {
          builds++;
          // A client made before the edit, kept by whatever holds it.
          router.findProxyForUri(
            Uri.parse('$_server/api/models'),
            explicitOverride: ServerTailscaleRouting.always,
          );
          return _server;
        });
        bench.container.listen(provider, (_, _) {});
        await pumpEventQueue();

        router.setServerOverrides([
          (url: _server, routing: ServerTailscaleRouting.auto),
        ]);
        await pumpEventQueue(times: 100);

        check(builds).equals(2);
        check(bench.container.read(provider).hasError).isTrue();
      },
    );

    test(
      'not when a dependency already moved it on to another server',
      () async {
        saved(_server, ServerTailscaleRouting.always);
        final gate = Completer<void>();
        final provider = FutureProvider<String>((ref) async {
          final url = ref.watch(bench.address);
          bench.builds[url] = (bench.builds[url] ?? 0) + 1;
          // The other server's answer is held; this one's request is refused.
          if (url == _other) {
            await gate.future;
            return url;
          }
          router.findProxyForUri(Uri.parse('$url/api/models'));
          return url;
        });
        bench.container.listen(provider, (_, _) {});
        await pumpEventQueue();
        check(bench.container.read(provider).hasError).isTrue();

        bench.container.read(bench.address.notifier).go(_other);
        await pumpEventQueue();
        // What would have let the first request go comes meanwhile.
        router.setServerOverrides([]);
        await pumpEventQueue();
        gate.complete();
        await pumpEventQueue();

        check(bench.builds).deepEquals({_server: 1, _other: 1});
        check(bench.container.read(provider).value).equals(_other);
      },
    );

    test(
      'not while a read of its own after the refusal is under way',
      () async {
        saved(_server, ServerTailscaleRouting.always);
        final gate = Completer<void>();
        var builds = 0;
        final provider = FutureProvider<String>((ref) async {
          builds++;
          if (builds == 1) {
            router.findProxyForUri(Uri.parse('$_server/api/models'));
          } else {
            await gate.future;
          }
          return _server;
        });
        bench.container.listen(provider, (_, _) {});
        await pumpEventQueue();
        check(bench.container.read(provider).hasError).isTrue();

        // A Retry reads it again, and what lets it go comes meanwhile.
        bench.container.invalidate(provider);
        await pumpEventQueue();
        router.setServerOverrides([]);
        await pumpEventQueue();
        gate.complete();
        await pumpEventQueue();

        check(builds).equals(2);
        check(bench.container.read(provider).value).equals(_server);
      },
    );

    /// A read whose client names what [named] gives when it builds, telling
    /// [built] each time; held at [gate] on its first build, if given.
    FutureProvider<String> namedRead(
      ServerTailscaleRouting Function() named,
      void Function() built, {
      Future<void>? gate,
    }) {
      var first = true;
      final provider = FutureProvider<String>((ref) async {
        built();
        Object? refusal;
        try {
          router.findProxyForUri(
            Uri.parse('$_server/api/models'),
            explicitOverride: named(),
          );
        } on TailscaleRouteRefused catch (error) {
          refusal = error;
        }
        if (first && gate != null) await gate;
        first = false;
        if (refusal != null) throw refusal;
        return _server;
      });
      bench.container.listen(provider, (_, _) {});
      return provider;
    }

    test('once, when its server is edited while its refusal is on its way, '
        'though its client still names Always', () async {
      saved(_server, ServerTailscaleRouting.always);
      final gate = Completer<void>();
      var builds = 0;
      final provider = namedRead(
        () => ServerTailscaleRouting.always,
        () => builds++,
        gate: gate.future,
      );
      await pumpEventQueue();
      saved(_server, ServerTailscaleRouting.auto);
      await pumpEventQueue();
      gate.complete();
      await pumpEventQueue(times: 100);

      check(builds).equals(2);
      check(bench.container.read(provider).hasError).isTrue();
    });

    test('when one of two servers saved Always at its address is set to '
        'Direct only, and the other once per change', () async {
      router.setServerOverrides([
        (url: _server, routing: ServerTailscaleRouting.always),
        (url: _server, routing: ServerTailscaleRouting.always),
      ]);
      var named = ServerTailscaleRouting.always;
      var editedBuilds = 0, otherBuilds = 0;
      final edited = namedRead(() => named, () => editedBuilds++);
      final other = namedRead(
        () => ServerTailscaleRouting.always,
        () => otherBuilds++,
      );
      await pumpEventQueue();
      check(bench.container.read(edited).hasError).isTrue();

      named = ServerTailscaleRouting.never;
      router.setServerOverrides([
        (url: _server, routing: ServerTailscaleRouting.never),
        (url: _server, routing: ServerTailscaleRouting.always),
      ]);
      await pumpEventQueue(times: 100);

      check(editedBuilds).equals(2);
      check(bench.container.read(edited).value).equals(_server);
      check(otherBuilds).equals(2);
      check(bench.container.read(other).hasError).isTrue();
    });

    test('in the child container that owns it', () async {
      saved(_server, ServerTailscaleRouting.always);
      var builds = 0;
      final scoped = FutureProvider<String>((ref) async {
        builds++;
        router.findProxyForUri(Uri.parse('$_server/api/models'));
        return _server;
      }, dependencies: const []);
      final child = ProviderContainer(
        parent: bench.container,
        overrides: [scoped],
      );
      addTearDown(child.dispose);
      child.listen(scoped, (_, _) {});
      await pumpEventQueue();
      check(child.read(scoped).hasError).isTrue();

      router.setServerOverrides([]);
      await pumpEventQueue();

      check(builds).equals(2);
      check(child.read(scoped).value).equals(_server);
    });

    test(
      'at once, when what lets it go came before its refusal arrived',
      () async {
        saved(_server, ServerTailscaleRouting.always);
        final gate = Completer<void>();
        final provider = await refusedRead(gate: gate.future);
        // The routing changes while the refused read is still on its way.
        router.setServerOverrides([]);
        await pumpEventQueue();
        gate.complete();
        await pumpEventQueue();

        check(bench.builds[_server]).equals(2);
        check(bench.container.read(provider).value).equals(_server);
      },
    );
  });
}
