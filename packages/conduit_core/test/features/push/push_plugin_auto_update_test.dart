import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart'
    show HermesDashboardRequestWithdrawn;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDashboardResponse;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:conduit_core/features/push/services/push_plugin_auto_update.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _pinned = kConduitHermesPluginVersion;

void main() {
  test('a plugin is older only by a plain version compare', () {
    for (final (installed, carried, older) in [
      ('1.4.0', '1.5.1', true),
      ('1.5', '1.5.1', true),
      ('1.10.0', '1.9.0', false),
      ('1.5.1', '1.5.1', false),
      ('1.6.0', '1.5.1', false),
      ('1.5.1-dev', '1.6.0', false),
      ('v1.4.0', '1.5.1', false),
      (null, '1.5.1', false),
      ('1.4.0', null, false),
      // Components past what an int holds read as unparseable, never throw.
      ('1.0.9223372036854775808', '1.5.1', false),
      ('999999999999999999999.0.0', '1.5.1', false),
      ('1.4.0', '1.99999999999999999999', false),
    ]) {
      check(
        because: '$installed → $carried',
        pushPluginOlder(installed, carried),
      ).equals(older);
    }
  });

  group('whether Conduit updates a plugin by itself', () {
    final now = DateTime(2026, 12, 22, 12);
    PushPluginUpdateSkip? decide({
      bool automatic = true,
      bool updatable = true,
      String? installed = '1.4.0',
      String? carried = '1.5.1',
      bool busy = false,
      PushPluginUpdateFailure? failure,
      Duration? triedAgo,
    }) => pushPluginUpdateSkip(
      automatic: automatic,
      updatable: updatable,
      installed: installed,
      carried: carried,
      busy: busy,
      now: now,
      failure: failure,
      lastAttempt: triedAgo == null ? null : now.subtract(triedAgo),
    );

    // updatable: an Open WebUI admin, or a Hermes dashboard connection to
    // its own profile; not: an Open WebUI user, a Hermes gateway API
    // connection, another profile, or no plugin at all (LibreChat, Direct,
    // Apple have no probe that says so).
    for (final (name, skip, expected)
        in <(String, PushPluginUpdateSkip?, PushPluginUpdateSkip?)>[
          ('an older plugin an admin may replace', decide(), null),
          (
            'automatic updates off',
            decide(automatic: false),
            PushPluginUpdateSkip.switchedOff,
          ),
          (
            'an account that may not replace it',
            decide(updatable: false),
            PushPluginUpdateSkip.notUpdatable,
          ),
          (
            'the same version',
            decide(installed: '1.5.1'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a newer one: never a downgrade',
            decide(installed: '1.6.0'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a version that does not parse',
            decide(installed: 'dev'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'no installed version',
            decide(installed: null),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a Hermes reply of this app may be on its way',
            decide(busy: true),
            PushPluginUpdateSkip.busy,
          ),
          (
            'tried an hour ago in this app run',
            decide(triedAgo: const Duration(hours: 1)),
            PushPluginUpdateSkip.triedRecently,
          ),
          (
            'tried a day ago: the daily check tries again',
            decide(triedAgo: const Duration(days: 1)),
            null,
          ),
          (
            'an earlier app run failed: this run tries again',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.1',
                installed: '1.4.0',
              ),
            ),
            null,
          ),
          (
            'Hermes refused this version: only the user tries again',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.1',
                installed: '1.4.0',
                refused: true,
              ),
            ),
            PushPluginUpdateSkip.refused,
          ),
          (
            'a refusal of an older carried version does not hold back a newer',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.0',
                installed: '1.4.0',
                refused: true,
              ),
            ),
            null,
          ),
        ]) {
      test(name, () => check(skip).equals(expected));
    }
  });

  test('an update that did not finish reads back as stored', () {
    const failure = PushPluginUpdateFailure(
      version: '1.5.1',
      installed: '1.4.0',
      refused: true,
    );
    check(PushPluginUpdateFailure.fromJson(failure.toJson())).equals(failure);
    check(PushPluginUpdateFailure.fromJson({'installed': '1.4.0'})).isNull();
  });

  group('a Hermes dashboard update', () {
    const target = HermesPushTarget(
      connectionId: 'conn-1',
      label: 'Hermes',
      baseUrl: 'https://hermes.test',
      mode: HermesBackendMode.desktopGateway,
    );
    late _Dashboard dashboard;
    late HermesDashboardPushBackend backend;
    late ProviderContainer container;

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      dashboard = _Dashboard();
      backend = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'default',
      );
      container = ProviderContainer();
      addTearDown(container.dispose);
    });

    PushPluginUpdates updates() =>
        container.read(pushPluginUpdatesProvider.notifier);

    test('counts as done by the version on disk, and a check that fails '
        'right after it does not fail setup', () {
      fakeAsync((async) {
        PushProbe? probe;
        dashboard.helloFailsAfterInstall = true;
        updates().probe(target, backend, () {}).then((it) => probe = it);
        async.elapse(const Duration(minutes: 2));
        check(probe).isNotNull()
          ..has((it) => it.isReady, 'ready').isTrue()
          ..has((it) => it.pluginVersion, 'running').equals('1.0.0')
          ..has((it) => it.installedPluginVersion, 'on disk').equals(_pinned)
          ..has((it) => it.serverVersion, 'Hermes').equals('1.0.4');
        check(container.read(pushPluginUpdatesProvider).updatedTo)
            .deepEquals({target.scope: _pinned});
      });
    });

    test(
      'keeps the version it confirmed when the disk cannot be read again',
      () {
        fakeAsync((async) {
          PushProbe? probe;
          dashboard.hubFailsAfterInstall = true;
          updates().probe(target, backend, () {}).then((it) => probe = it);
          async.elapse(const Duration(minutes: 2));
          check(probe).isNotNull()
            ..has((it) => it.pluginVersion, 'running').equals('1.0.0')
            ..has((it) => it.installedPluginVersion, 'on disk').equals(_pinned)
            // Not read now is unknown, not the one read before.
            ..has((it) => it.serverVersion, 'Hermes').isNull();
        });
      },
    );

    test('is held by a turn that starts while it reads, and tried at the '
        'next check', () {
      fakeAsync((async) {
        final runs = container.read(hermesRunRegistryProvider);
        final run = hermesRunKey(
          ownerConversationId: 'chat-1',
          assistantMessageId: 'reply-1',
        );
        late final CancelToken token;
        dashboard.onProfileRead = () =>
            token = runs.registerPending(run, onCancelled: () {});
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(dashboard.installed).equals('1.0.0');
        check(container.read(pushPluginUpdatesProvider).failures).isEmpty();

        dashboard.onProfileRead = null;
        runs.complete(run, cancelToken: token);
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(dashboard.installed).equals(_pinned);
      });
    });

    test('that outlives its request is unfinished, the setup goes on with '
        'what the server says, and is done once the disk shows it', () {
      fakeAsync((async) {
        PushProbe? probe;
        dashboard.installTimesOut = true;
        updates().probe(target, backend, () {}).then((it) => probe = it);
        async.elapse(const Duration(minutes: 1));
        check(dashboard.calls.last).not((it) => it.contains('install'));
        check(probe).isNotNull()
          ..has((it) => it.isReady, 'ready').isTrue()
          ..has((it) => it.installedPluginVersion, 'on disk').equals('1.0.0');
        check(container.read(pushPluginUpdatesProvider).failures).deepEquals({
          target.scope: const PushPluginUpdateFailure(
            version: _pinned,
            installed: '1.0.0',
          ),
        });

        // Hermes finished it meanwhile.
        async.elapse(const Duration(minutes: 2));
        updates().probe(target, backend, () {}).then((it) => probe = it);
        async.elapse(const Duration(minutes: 1));
        check(probe?.installedPluginVersion).equals(_pinned);
        check(container.read(pushPluginUpdatesProvider).failures).isEmpty();
        check(dashboard.installs).equals(1);
      });
    });

    for (final removed in [false, true]) {
      test('${removed ? 'a connection removed' : 'the switch turned off'} as '
          'its request is about to go sends nothing, and is no try', () {
        fakeAsync((async) {
          var gone = false;
          Object? error;
          void checkpoint() {
            if (gone) throw const FormatException('overtaken');
          }

          dashboard.onSend = () => removed
              ? gone = true
              : unawaited(updates().setAutomatic(false));
          updates()
              .probe(target, backend, checkpoint)
              .then<void>((_) {}, onError: (Object e) => error = e);
          async.elapse(const Duration(minutes: 1));
          check(dashboard.installs).equals(0);
          check(container.read(pushPluginUpdatesProvider).failures).isEmpty();
          // The setup ends as overtaken, not as a failed update.
          removed
              ? check(error).isA<FormatException>()
              : check(error).isNull();

          dashboard.onSend = null;
          gone = false;
          updates().setAutomatic(true);
          updates().probe(target, backend, checkpoint);
          async.elapse(const Duration(minutes: 1));
          check(dashboard.installs).equals(1);
        });
      });
    }

    test('is never followed by a gateway restart, and installs once: later '
        'checks and app runs go by the disk', () {
      fakeAsync((async) {
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        updates().probe(target, backend, () {});
        async.elapse(const Duration(days: 2));
        // Another app run, or another phone.
        final other = ProviderContainer();
        addTearDown(other.dispose);
        other
            .read(pushPluginUpdatesProvider.notifier)
            .probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(dashboard.calls.where((call) => call.startsWith('POST')))
            .deepEquals(['POST /api/dashboard/agent-plugins/install']);
      });
    });

    test('that did not finish is forgotten once the version is on disk, '
        'before Hermes runs it', () {
      fakeAsync((async) {
        dashboard.installAnswer = const HermesDashboardResponse(
          400,
          '{"detail":"Clone failed: network unreachable"}',
        );
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(container.read(pushPluginUpdatesProvider).failures).isNotEmpty();

        // Someone ran the install command on the server.
        dashboard.installed = _pinned;
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(container.read(pushPluginUpdatesProvider).failures).isEmpty();
      });
    });

    // Hermes swaps the plugin's modules in its running gateway as it
    // installs, and the plugin keeps a running turn's reply in them.
    test('waits while a turn of this app runs, not for a watch left out '
        'after one', () {
      fakeAsync((async) {
        container
            .read(hermesPushWatchesProvider)
            .record('conn-1', 'turn', ttl: const Duration(hours: 6));
        final runs = container.read(hermesRunRegistryProvider);
        final run = hermesRunKey(
          ownerConversationId: 'chat-1',
          assistantMessageId: 'reply-1',
        );
        final token = runs.registerPending(run, onCancelled: () {});
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(dashboard.installed).equals('1.0.0');

        runs.complete(run, cancelToken: token);
        updates().probe(target, backend, () {});
        async.elapse(const Duration(minutes: 1));
        check(dashboard.installed).equals(_pinned);
      });
    });
  });
}

/// A Hermes dashboard on its default profile with plugin 1.0.0 on disk,
/// which an install moves to 1.2.0.
final class _Dashboard implements HermesDashboardClient {
  final calls = <String>[];
  String installed = '1.0.0';
  bool helloFailsAfterInstall = false;
  bool hubFailsAfterInstall = false;
  void Function()? onProfileRead;

  /// Runs as the install request is about to be sent.
  void Function()? onSend;

  /// The install outlives its request, and finishes on the server later.
  bool installTimesOut = false;
  int installs = 0;
  HermesDashboardResponse? installAnswer;
  bool _installedNow = false;
  int _hubReads = 0;

  @override
  Future<HermesDashboardResponse> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) async {
    calls.add('$method $path');
    switch (path) {
      case '/api/plugins/conduit/v1/hello':
        if (helloFailsAfterInstall && _installedNow) {
          return const HermesDashboardResponse(502, '');
        }
        return const HermesDashboardResponse(
          200,
          '{"ok":true,"plugin":"conduit","version":"1.0.0","proto":1}',
        );
      case '/api/dashboard/plugins/hub':
        // The first read after the install confirms it.
        if (hubFailsAfterInstall && _installedNow && _hubReads++ > 0) {
          return const HermesDashboardResponse(502, '');
        }
        return HermesDashboardResponse(
          200,
          jsonEncode({
            'plugins': [
              {
                'name': 'conduit',
                'version': installed,
                'runtime_status': 'enabled',
              },
            ],
          }),
        );
      case '/api/status':
        return hubFailsAfterInstall && _installedNow
            ? const HermesDashboardResponse(502, '')
            : const HermesDashboardResponse(200, '{"version":"1.0.4"}');
      case '/api/profiles/active':
        onProfileRead?.call();
        return const HermesDashboardResponse(200, '{"current":"default"}');
      case '/api/dashboard/agent-plugins/install':
        // The transport's own wait, such as a renewed sign-in.
        await Future<void>.delayed(const Duration(seconds: 1));
        onSend?.call();
        if (beforeSend?.call() == false) {
          throw const HermesDashboardRequestWithdrawn();
        }
        installs++;
        if (installTimesOut) {
          Timer(const Duration(minutes: 2), () => installed = _pinned);
          await Future<void>.delayed(const Duration(seconds: 30));
          throw TimeoutException('deadline');
        }
        await Future<void>.delayed(const Duration(seconds: 20));
        if (installAnswer case final answer?) return answer;
        installed = _pinned;
        _installedNow = true;
        return const HermesDashboardResponse(
          200,
          '{"ok":true,"plugin_name":"conduit","enabled":true}',
        );
    }
    return const HermesDashboardResponse(200, '{}');
  }

  @override
  Future<bool> gatewayRunning() async => true;

  @override
  void close() {}
}
