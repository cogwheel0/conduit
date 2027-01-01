import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_news.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

/// Lists [ids], and counts how often it was asked.
final class _Sessions implements HttpClientAdapter {
  List<String> ids = ['stored-1'];
  int reads = 0;

  /// Holds the next answer, which has what was there as it was asked for.
  Completer<void>? hold;

  /// How long each answer takes.
  Duration takes = Duration.zero;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    final list =
        path == '/api/sessions' &&
        options.uri.queryParameters['archived'] != 'only';
    if (list) reads++;
    final rows = [
      if (list)
        for (final id in ids) {'id': id, 'title': 'Chat $id'},
    ];
    if (list) {
      final held = hold;
      hold = null;
      await held?.future;
      if (takes > Duration.zero) await Future<void>.delayed(takes);
    }
    return ResponseBody.fromString(
      jsonEncode(
        path == '/api/status'
            ? {'auth_required': false, 'gateway_running': true}
            : {'sessions': rows, 'data': rows},
      ),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

const _second = Duration(seconds: 1);

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  HermesDesktopApiService gatewayService(EditGateway gateway, _Sessions rest) =>
      HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.legacyToken,
          desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
        ),
        dio: Dio()..httpClientAdapter = rest,
        rpc: HermesDesktopRpcClient(
          channelFactory: (_, _, {httpClient}) => gateway.channel,
        ),
      );

  ProviderContainer containerFor(
    HermesBackendService service, {
    AppLifecyclePort? lifecycle,
  }) {
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) {
          if (service is HermesDesktopApiService) {
            followHermesSessionNews(ref, service);
          }
          return service;
        }),
        if (lifecycle != null)
          appLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(service.close);
    addTearDown(container.dispose);
    return container;
  }

  Iterable<String> listed(ProviderContainer container) =>
      container.read(hermesSessionsProvider).value!.map((s) => s.id);

  void tell(EditGateway gateway, Map<String, Object?> payload) =>
      gateway.incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': 'sessions.changed',
            'session_id': '',
            'payload': payload,
          },
        }),
      );

  Map<String, Object?> changes(
    List<String> ids, {
    List<String> deleted = const [],
  }) => {
    'profiles': ['default'],
    'changes': [
      {
        'profile': 'default',
        'seq': 1,
        'session_ids': ids,
        'deleted_ids': deleted,
        'full_refresh': false,
      },
    ],
  };

  group('the gateway tells that sessions changed', () {
    /// The list read once and shown, with a socket open.
    void shown(
      void Function(
        FakeAsync async,
        EditGateway gateway,
        _Sessions rest,
        ProviderContainer container,
      )
      body,
    ) => fakeAsync((async) {
      final gateway = EditGateway();
      final rest = _Sessions();
      final service = gatewayService(gateway, rest);
      final container = containerFor(service, lifecycle: FakeAppLifecycle())
        ..listen(hermesSessionsProvider, (_, _) {});
      async.elapse(_second);
      unawaited(service.pendingDecisionsForSession('stored-1'));
      async.elapse(_second);
      check(service.rpc.isReady).isTrue();
      check(rest.reads).equals(1);
      body(async, gateway, rest, container);
    });

    for (final (name, payload) in [
      ('naming a new one', changes(['stored-2'])),
      ('of an older Hermes, naming none', <String, Object?>{}),
    ]) {
      test('$name: a chat begun elsewhere is listed', () {
        shown((async, gateway, rest, container) {
          rest.ids = ['stored-2', 'stored-1'];
          tell(gateway, payload);
          async.elapse(_second);
          check(listed(container)).deepEquals(['stored-2', 'stored-1']);
          check(rest.reads).equals(2);
          check(container.read(hermesSessionNewsProvider).count).equals(1);
        });
      });
    }

    test('again and again: at once, then once in ten seconds, the last '
        'change included', () {
      shown((async, gateway, rest, container) {
        for (var i = 0; i < 6; i++) {
          tell(gateway, changes(['stored-2']));
          async.elapse(const Duration(seconds: 2));
        }
        check(rest.reads).equals(3);
        rest.ids = ['stored-3', 'stored-1'];
        tell(gateway, changes(['stored-3']));
        async.elapse(const Duration(seconds: 10));
        check(listed(container)).deepEquals(['stored-3', 'stored-1']);
        check(rest.reads).equals(4);
        async.elapse(const Duration(minutes: 5));
        check(rest.reads).equals(4);
      });
    });

    test(
      'again and again while a read takes long: it ends, and one more follows',
      () {
        shown((async, gateway, rest, container) {
          rest
            ..takes = const Duration(seconds: 12)
            ..ids = ['stored-2', 'stored-1'];
          for (var i = 0; i < 10; i++) {
            tell(gateway, changes(['stored-2']));
            async.elapse(const Duration(seconds: 2));
          }
          check(listed(container)).deepEquals(['stored-2', 'stored-1']);
          rest.ids = ['stored-3', 'stored-1'];
          tell(gateway, changes(['stored-3']));
          async.elapse(const Duration(seconds: 40));
          check(listed(container)).deepEquals(['stored-3', 'stored-1']);
          final reads = rest.reads;
          async.elapse(const Duration(minutes: 5));
          check(rest.reads).equals(reads);
        });
      },
    );

    test('while the app is away: read as somebody comes back to the list', () {
      shown((async, gateway, rest, container) {
        final lifecycle = container.read(appLifecycleProvider);
        container.listen(hermesFailedListReadsProvider, (_, _) {});
        (lifecycle as FakeAppLifecycle).emit(AppLifecyclePhase.paused);
        rest.ids = ['stored-2', 'stored-1'];
        tell(gateway, changes(['stored-2']));
        async.elapse(const Duration(seconds: 20));
        check(rest.reads).equals(1);
        lifecycle.emit(AppLifecyclePhase.resumed);
        async.elapse(_second);
        check(listed(container)).deepEquals(['stored-2', 'stored-1']);
        check(rest.reads).equals(2);
      });
    });

    for (final late in [false, true]) {
      test(
        'while the app is away and an older read is out: read again, '
        '${late ? 'though that is still out' : 'once that has answered'}',
        () {
          shown((async, gateway, rest, container) {
            final lifecycle = container.read(appLifecycleProvider);
            container.listen(hermesFailedListReadsProvider, (_, _) {});
            final held = rest.hold = Completer<void>();
            container.invalidate(hermesSessionsProvider);
            async.elapse(_second);
            check(rest.reads).equals(2);
            (lifecycle as FakeAppLifecycle).emit(AppLifecyclePhase.paused);
            rest.ids = ['stored-2', 'stored-1'];
            tell(gateway, changes(['stored-2']));
            async.elapse(_second);
            if (!late) held.complete();
            async.elapse(_second);
            lifecycle.emit(AppLifecyclePhase.resumed);
            async.elapse(_second);
            if (late) held.complete();
            async.elapse(_second);
            check(listed(container)).deepEquals(['stored-2', 'stored-1']);
            check(rest.reads).equals(3);
          });
        },
      );
    }

    test('a chat whose answer is on its way here is left to its end, unless '
        'another changed or went with it', () {
      shown((async, gateway, rest, container) {
        gateway.incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'session.info',
              'session_id': 'rt-1',
              'payload': {'running': true},
            },
          }),
        );
        async.elapse(_second);
        tell(gateway, changes(['stored-1']));
        async.elapse(const Duration(seconds: 20));
        check(rest.reads).equals(1);

        tell(gateway, changes(['stored-1', 'stored-2']));
        async.elapse(const Duration(seconds: 20));
        check(rest.reads).equals(2);

        tell(gateway, changes(['stored-1'], deleted: ['stored-2']));
        async.elapse(const Duration(seconds: 20));
        check(rest.reads).equals(3);
      });
    });
  });

  test('a socket opened long after the list was read has it read again, one '
      'opened soon after does not', () {
    for (final late in [false, true]) {
      fakeAsync((async) {
        final rest = _Sessions();
        final service = gatewayService(EditGateway(), rest);
        containerFor(service).listen(hermesSessionsProvider, (_, _) {});
        async.elapse(late ? const Duration(minutes: 2) : _second);
        unawaited(service.pendingDecisionsForSession('stored-1'));
        async.elapse(const Duration(seconds: 30));
        check(service.rpc.isReady).isTrue();
        check(rest.reads).equals(late ? 2 : 1);
      });
    }
  });

  test('the API server\'s list is read again '
      'as somebody comes back to it, once a minute at most', () {
    fakeAsync((async) {
      final rest = _Sessions();
      final lifecycle = FakeAppLifecycle();
      final container = containerFor(
        HermesApiService(
          config: const HermesConfig(
            enabled: true,
            baseUrl: 'https://hermes.example',
            apiKey: 'synthetic-key',
          ),
          dio: Dio()..httpClientAdapter = rest,
        ),
        lifecycle: lifecycle,
      )..listen(hermesSessionsProvider, (_, _) {});
      ProviderSubscription<void> look() =>
          container.listen(hermesFailedListReadsProvider, (_, _) {});
      void comeBack() {
        lifecycle
          ..emit(AppLifecyclePhase.paused)
          ..emit(AppLifecyclePhase.resumed);
        async.elapse(_second);
      }

      var onScreen = look();
      async.elapse(_second);
      comeBack();
      check(rest.reads).equals(1);

      // Looked at all along, it is not asked for on a timer.
      async.elapse(const Duration(minutes: 5));
      check(rest.reads).equals(1);

      rest.ids = ['stored-2', 'stored-1'];
      comeBack();
      check(listed(container)).deepEquals(['stored-2', 'stored-1']);
      comeBack();
      check(rest.reads).equals(2);

      // Out of sight it is left alone, and read as it is shown again.
      onScreen.close();
      async.elapse(const Duration(minutes: 2));
      comeBack();
      check(rest.reads).equals(2);
      onScreen = look();
      async.elapse(_second);
      check(rest.reads).equals(3);
    });
  });
}
