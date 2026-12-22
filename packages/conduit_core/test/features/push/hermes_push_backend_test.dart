import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart'
    show kMaxHermesJsonResponseBytes;
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart'
    show HermesDashboardRequestWithdrawn, HermesDashboardUnavailable;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

const _subscription = PushServerSubscription(
  sid: 'AAAAAAAAAAAAAAAAAAAAAA',
  did: 'device-1',
  endpoint: 'https://relay.test/v1/push/one',
  p256dh: 'BPUBLIC',
  auth: 'AUTH',
  events: ['reply', 'reply_failed', 'cron'],
  label: 'iOS',
  platform: 'ios',
);

void main() {
  group('helpers', () {
    test('the install command pins the commit and names the profile', () {
      check(hermesPluginInstallCommand(ref: '')).equals(
        'hermes plugins install cogwheel0/conduit-hermes-push --enable'
        ' && hermes gateway restart',
      );
      check(hermesPluginInstallCommand(profile: 'work', ref: 'a' * 40)).equals(
        "hermes -p 'work' plugins install cogwheel0/conduit-hermes-push"
        " --ref ${'a' * 40} --enable && hermes -p 'work' gateway restart",
      );
      check(hermesPluginInstallCommand(profile: 'default'))
          .isNotNull()
          .not((it) => it.contains(' -p '));
    });

    test('a malformed pin is left out of the command', () {
      for (final ref in ['abc', 'A' * 40, 'g' * 40, '${'a' * 40} ; rm -rf /']) {
        check(hermesPluginInstallCommand(ref: ref))
            .isNotNull()
            .not((it) => it.contains('--ref'));
      }
    });

    test('a profile that is not a Hermes profile name gets no command', () {
      for (final profile in [
        'work; rm -rf ~',
        r'$(id)',
        'Work',
        '-p',
        "it's",
        'a' * 65,
      ]) {
        check(hermesPluginInstallCommand(profile: profile)).isNull();
      }
      check(hermesPluginInstallCommand(profile: 'team-a_1'))
          .isNotNull()
          .contains("-p 'team-a_1'");
    });

    test('the plugin pin is empty until the mirror publishes, or a full SHA', () {
      // An empty pin is allowed only until the first mirror publish; any
      // other value must name one commit.
      check(
        kConduitHermesPluginRef.isEmpty ||
            RegExp(r'^[0-9a-f]{40}$').hasMatch(kConduitHermesPluginRef),
      ).isTrue();
      check(kConduitHermesPluginPinned)
          .equals(kConduitHermesPluginRef.isNotEmpty);
      check(hermesPluginRefIsPinned('a' * 40)).isTrue();
      check(hermesPluginRefIsPinned('a' * 39)).isFalse();
      check(hermesPluginRefIsPinned('A' * 40)).isFalse();
      check(hermesPluginRefIsPinned('')).isFalse();
    });

    test('finds the profile and root of an API server URL', () {
      check(HermesApiPushBackend.rootOf('https://h.test/p/work/v1/'))
          .equals('https://h.test/p/work');
      check(hermesApiProfile('https://h.test/p/work')).equals('work');
      check(hermesApiProfile('https://h.test')).isNull();
    });

    test('adds conduit to a job delivery and removes it', () {
      check(hermesDeliverWithConduit(null, notify: true))
          .equals('local,conduit');
      check(hermesDeliverWithConduit('', notify: true)).equals('local,conduit');
      check(hermesDeliverWithConduit('telegram', notify: true))
          .equals('telegram,conduit');
      check(hermesDeliverWithConduit('telegram, conduit', notify: true))
          .equals('telegram,conduit');
      check(hermesDeliverWithConduit('local,conduit', notify: false))
          .equals('local');
      check(hermesDeliverWithConduit('conduit', notify: false)).equals('local');
      check(hermesDeliverIncludesConduit('telegram, conduit')).isTrue();
      check(hermesDeliverIncludesConduit('local')).isFalse();
    });

    test('names push endpoint statuses like Open WebUI does', () {
      check(pushStatusCategory(201)).isNull();
      check(pushStatusCategory(410)).equals('gone');
      check(pushStatusCategory(413)).equals('too_large');
      check(pushStatusCategory(429)).equals('rate_limited');
      check(pushStatusCategory(502)).equals('server_error');
      check(pushStatusCategory(400)).equals('rejected');
      check(pushStatusCategory(0)).equals('network');
    });
  });

  group('API server', () {
    late _Gateway gateway;
    late HermesApiPushBackend backend;

    setUp(() {
      gateway = _Gateway();
      backend = HermesApiPushBackend(
        root: 'https://h.test/p/work',
        dio: Dio(BaseOptions(headers: {'Authorization': 'Bearer key'}))
          ..httpClientAdapter = gateway,
      );
    });

    test('hello: the plugin is ready on a Hermes it can name', () async {
      final probe = await backend.probe();
      check(probe.isReady).isTrue();
      check(probe.pluginVersion).equals('1.0.0');
      check(probe.serverVersion).equals('0.21.6');
      final [request, health] = gateway.requests;
      check(request.uri.toString())
          .equals('https://h.test/p/work/api/platforms/conduit/events');
      check(request.headers['Authorization']).equals('Bearer key');
      check(jsonDecode(request.data as String) as Map)
          .deepEquals({'op': 'hello'});
      check(health.uri.toString()).equals('https://h.test/p/work/health');
    });

    test('a strictly older plugin comes with the command that updates it',
        () async {
      for (final (version, older) in [
        ('1.0.0', true),
        (kConduitHermesPluginVersion, false),
        ('99.0.0', false),
        ('1.0.0-dev', false),
      ]) {
        gateway.pluginVersion = version;
        check(because: version, (await backend.probe()).hermesUpdateCommand)
            .equals(
          older
              ? "hermes -p 'work' plugins install"
                    ' cogwheel0/conduit-hermes-push --force'
                    ' --ref $kConduitHermesPluginRef --enable'
              : null,
        );
      }
    });

    // A body nobody reads is not left downloading.
    test('a health answer that is refused is cancelled', () async {
      gateway.healthStatus = 503;
      final probe = await backend.probe();
      check(probe.isReady).isTrue();
      check(probe.serverVersion).isNull();
      await pumpEventQueue();
      check(gateway.healthCancelled).isTrue();
    });

    test('a health answer that trickles in is given up and cancelled', () {
      onFakeTime(() async {
        gateway.healthTrickles = true;
        final probe = await backend.probe();
        check(probe.isReady).isTrue();
        check(probe.serverVersion).isNull();
        await pumpEventQueue();
        check(gateway.healthCancelled).isTrue();
      });
    });

    test('an op answer that trickles in is given up and cancelled', () {
      onFakeTime(() async {
        gateway.opTrickles = true;
        final probe = await backend.probe();
        check(probe.outcome).equals(PushProbeOutcome.failed);
        check(probe.failure?.reason)
            .equals(PushFailureReason.serverUnreachable);
        await pumpEventQueue();
        check(gateway.opCancelled).isTrue();
      });
    });

    test('hello: 503 means the plugin is missing or not loaded', () async {
      gateway.status = 503;
      gateway.code = 'platform_unavailable';
      final probe = await backend.probe();
      check(probe.outcome).equals(PushProbeOutcome.needsHermesPlugin);
      check(probe.hermesInstallCommand).isNotNull().contains("hermes -p 'work'");
      check(probe.canInstallHermesPlugin).isFalse();
    });

    for (final code in [
      'conduit_auth_failed',
      'conduit_api_key_unusable',
      'conduit_auth_unavailable',
    ]) {
      test('hello: 401 $code is an auth error', () async {
        gateway.status = 401;
        gateway.code = code;
        final probe = await backend.probe();
        check(probe.outcome).equals(PushProbeOutcome.failed);
        check(probe.failure).isNotNull()
          ..has(
            (f) => f.reason,
            'reason',
          ).equals(PushFailureReason.hermesAuthFailed)
          ..has((f) => f.detail, 'detail').equals(code);
      });
    }

    test('hello: a plain 404 means Hermes is too old', () async {
      gateway.status = 404;
      gateway.plainBody = '404: Not Found';
      check((await backend.probe()).outcome)
          .equals(PushProbeOutcome.serverTooOld);
    });

    test('hello: an unreachable server', () async {
      gateway.offline = true;
      final probe = await backend.probe();
      check(probe.outcome).equals(PushProbeOutcome.failed);
      check(probe.failure?.reason).equals(PushFailureReason.serverUnreachable);
    });

    test('subscribe with a test sends both ops and reads the status', () async {
      gateway.pushStatus = 201;
      final dispatch = await backend.subscribe(
        _subscription,
        testNonce: 'nonce-1',
      );
      check(gateway.ops).deepEquals(['subscribe', 'test']);
      check(gateway.bodies.first['sub'] as Map)
          .deepEquals(_subscription.toJson());
      check(gateway.bodies.last).deepEquals({
        'op': 'test',
        'sid': 'AAAAAAAAAAAAAAAAAAAAAA',
        'nonce': 'nonce-1',
      });
      check(dispatch).isNotNull()
        ..has((d) => d.failedAtServer, 'failedAtServer').isFalse()
        ..has((d) => d.diagnostics?.code, 'code').equals(201);
    });

    test('a test the endpoint refused fails at the server', () async {
      gateway.pushStatus = 410;
      final dispatch = await backend.requestTest(_subscription, 'nonce-2');
      check(dispatch.failedAtServer).isTrue();
      check(dispatch.diagnostics?.error).equals('gone');
    });

    test('an op error comes back as a rejection', () async {
      gateway.opError = 'invalid_sid';
      final error = await _backendError(backend.unsubscribe('nope'));
      check(error.failure).equals(
        const PushFailure(
          PushFailureReason.serverRejected,
          detail: 'invalid_sid',
        ),
      );
    });

    test('watch marks a session for six hours', () async {
      await backend.watch('session-9');
      check(gateway.bodies.single)
          .deepEquals({'op': 'watch', 'session_id': 'session-9', 'ttl': 21600});
    });

    test('list answers the subscribed sids', () async {
      gateway.sids = ['A', 'B'];
      check(await backend.listSids()).deepEquals(['A', 'B']);
    });

    test('a reply past the size limit is refused', () async {
      gateway.plainBody = ' ' * (kMaxHermesJsonResponseBytes + 1);
      final error = await _backendError(backend.listSids());
      check(error.failure).equals(
        const PushFailure(
          PushFailureReason.serverRejected,
          detail: 'response_too_large',
        ),
      );
    });

    test('a reply nested past the JSON limits is not decoded', () async {
      gateway.plainBody = '{"ok":true,"sids":${'[' * 200}${']' * 200}}';
      final error = await _backendError(backend.listSids());
      check(error.failure.detail).equals('invalid_response');
    });

    test('install is a command, not a request', () async {
      final error = await _backendError(backend.install());
      check(error.failure.reason).equals(PushFailureReason.installFailed);
      check(gateway.requests).isEmpty();
    });
  });

  group('dashboard', () {
    late _Dashboard dashboard;
    late HermesDashboardPushBackend backend;

    setUp(() {
      dashboard = _Dashboard();
      backend = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'default',
        pluginRef: _pin,
      );
    });

    test('hello 200 is ready on a Hermes it can name', () async {
      final probe = await backend.probe();
      check(probe.isReady).isTrue();
      check(probe.serverVersion).equals('0.21.6');
      // An older plugin than the pin's: its version on disk is read too.
      check(dashboard.calls).deepEquals([
        'GET /api/plugins/conduit/v1/hello',
        'GET /api/dashboard/plugins/hub',
        'GET /api/status',
      ]);
    });

    test("a Hermes version that doesn't come is given up", () {
      onFakeTime(() async {
        dashboard.statusHangs = true;
        final probe = await backend.probe();
        check(probe.isReady).isTrue();
        check(probe.serverVersion).isNull();
      });
    });

    test(
      'an unmounted route with the plugin enabled needs a restart',
      () async {
        dashboard.hello = const HermesDashboardResponse(
          404,
          '{"detail":"No such API endpoint: /api/plugins/conduit/v1/hello"}',
        );
        dashboard.hubRow = {'name': 'conduit', 'runtime_status': 'enabled'};
        final probe = await backend.probe();
        check(probe.outcome).equals(PushProbeOutcome.restartHermes);
      },
    );

    test('an unmounted route without the plugin needs it installed', () async {
      dashboard.hello = _unmounted;
      final probe = await backend.probe();
      check(probe.outcome).equals(PushProbeOutcome.needsHermesPlugin);
      check(probe.canInstallHermesPlugin).isTrue();
      check(probe.hermesInstallCommand).isNotNull().contains('--ref $_pin');
    });

    test('without a pinned commit there is only the command', () async {
      for (final ref in ['', 'not-a-sha', 'A' * 40]) {
        final dashboard = _Dashboard()..hello = _unmounted;
        final backend = HermesDashboardPushBackend(
          client: dashboard,
          profile: 'default',
          pluginRef: ref,
        );
        final probe = await backend.probe();
        check(probe.outcome).equals(PushProbeOutcome.needsHermesPlugin);
        check(probe.canInstallHermesPlugin).isFalse();
        check(probe.hermesInstallCommand)
            .isNotNull()
            .not((it) => it.contains('--ref'));
        final error = await _backendError(backend.install());
        check(error.failure).equals(
          const PushFailure(PushFailureReason.installFailed, detail: 'unpinned'),
        );
        check(dashboard.calls).not(
          (it) => it.contains('POST /api/dashboard/agent-plugins/install'),
        );
      }
    });

    test("this build's own pin decides one-tap install", () async {
      final dashboard = _Dashboard()..hello = _unmounted;
      final backend = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'default',
      );
      check((await backend.probe()).canInstallHermesPlugin)
          .equals(kConduitHermesPluginPinned);
    });

    test('another profile gets the command with its name', () async {
      final dashboard = _Dashboard()..hello = _unmounted;
      final backend = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'work',
        pluginRef: _pin,
      );
      final probe = await backend.probe();
      check(probe.outcome).equals(PushProbeOutcome.needsHermesPlugin);
      check(probe.canInstallHermesPlugin).isFalse();
      check(probe.hermesInstallCommand).isNotNull().contains("-p 'work'");
      // The hub answers for that profile.
      check(dashboard.calls)
          .contains('GET /api/dashboard/plugins/hub?profile=work');
      final error = await _backendError(backend.install());
      check(error.failure.detail).equals('use_command');
      check(dashboard.calls).not(
        (it) => it.contains('POST /api/dashboard/agent-plugins/install'),
      );
    });

    test('"Plugin not found" needs it installed or enabled', () async {
      dashboard.hello = const HermesDashboardResponse(
        404,
        '{"detail":"Plugin not found"}',
      );
      dashboard.hubRow = {'name': 'conduit', 'runtime_status': 'disabled'};
      check((await backend.probe()).outcome)
          .equals(PushProbeOutcome.needsHermesPlugin);
    });

    test('a dashboard without a plugin hub is too old', () async {
      dashboard.hello = const HermesDashboardResponse(404, '{"detail":"x"}');
      dashboard.hubStatus = 404;
      check((await backend.probe()).outcome)
          .equals(PushProbeOutcome.serverTooOld);
    });

    test('an expired dashboard sign-in needs sign-in', () async {
      dashboard.signedOut = true;
      check((await backend.probe()).outcome)
          .equals(PushProbeOutcome.signInNeeded);
    });

    test('a dashboard this device cannot reach is a failure, not sign-in', () async {
      dashboard.unavailable = true;
      final probe = await backend.probe();
      check(probe.outcome).equals(PushProbeOutcome.failed);
      check(probe.failure).isNotNull()
        ..has((f) => f.reason, 'reason').equals(PushFailureReason.serverRejected)
        ..has((f) => f.detail, 'detail').equals('dashboard_unavailable');
    });

    // A cookie session's own deadline, which is no Dio error.
    test('a request that times out is a server that cannot be reached', () async {
      const install = '/api/dashboard/agent-plugins/install';
      const unreachable = PushFailure(PushFailureReason.serverUnreachable);
      dashboard.timesOut = '/api/plugins/conduit/v1/hello';
      check((await backend.probe()).failure).equals(unreachable);

      for (final (path, row, call) in [
        (
          '/api/plugins/conduit/v1/events',
          null,
          () => backend.subscribe(_subscription),
        ),
        (install, null, backend.install),
        (
          '/api/dashboard/agent-plugins/conduit/enable',
          {'name': 'conduit', 'runtime_status': 'inactive'},
          backend.install,
        ),
        for (final step in [
          '/api/profiles/active',
          '/api/dashboard/plugins/hub',
          install,
        ])
          (
            step,
            _row('1.0.0'),
            () => backend.updatePlugin('1.2.0', () => true),
          ),
      ]) {
        dashboard
          ..timesOut = path
          ..hubRow = row;
        check(because: path, (await _backendError(call())).failure)
            .equals(unreachable);
      }

      // The restart after a one-tap install stays best effort.
      dashboard
        ..timesOut = '/api/gateway/restart'
        ..hubRow = null
        ..gatewayIsRunning = true;
      await backend.install();
      check(dashboard.calls.last)
          .equals('POST /api/gateway/restart?profile=default');
    });

    test('ops go to the events route for the profile', () async {
      final backend = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'work',
      );
      await backend.unsubscribe('AAAAAAAAAAAAAAAAAAAAAA');
      // A desktop-mode chat's watch goes the same way.
      await backend.watch('session-7');
      check(dashboard.calls).deepEquals([
        'POST /api/plugins/conduit/v1/events?profile=work',
        'POST /api/plugins/conduit/v1/events?profile=work',
      ]);
      check(dashboard.bodies).deepEquals([
        {'op': 'unsubscribe', 'sid': 'AAAAAAAAAAAAAAAAAAAAAA'},
        {'op': 'watch', 'session_id': 'session-7', 'ttl': 21600},
      ]);
    });

    test('install never forces, then restarts a running gateway', () async {
      dashboard.gatewayIsRunning = true;
      await backend.install();
      check(dashboard.calls).deepEquals([
        'GET /api/dashboard/plugins/hub',
        'POST /api/dashboard/agent-plugins/install',
        'POST /api/gateway/restart?profile=default',
      ]);
      check(dashboard.bodies.first as Map).deepEquals({
        'identifier': 'cogwheel0/conduit-hermes-push',
        'ref': _pin,
        'enable': true,
        'force': false,
      });
    });

    test('an older plugin on its own profile may be updated by the app, '
        'judged by the version on disk', () async {
      dashboard.hubRow = _row('1.0.0');
      final probe = await backend.probe();
      check(probe.pluginVersion).equals('1.0.0');
      check(probe.bundledVersion).equals(kConduitHermesPluginVersion);
      check(probe.pluginUpdatable).isTrue();
      check(probe.updateAvailable).isFalse();

      // The dashboard still runs 1.0.0, whose features count, but 1.2.0 is
      // on disk.
      dashboard.hubRow = _row('1.2.0');
      final updated = await backend.probe();
      check(updated.pluginVersion).equals('1.0.0');
      check(updated.installedPluginVersion).equals('1.2.0');
      check(updated.pluginUpdatable).isFalse();

      // Newer than this app's pin, put there by a newer app.
      dashboard.hubRow = _row('1.3.0');
      check((await backend.probe()).installedPluginVersion).equals('1.3.0');

      // An admin's off stays off.
      dashboard.hubRow = {..._row('1.0.0'), 'runtime_status': 'disabled'};
      check((await backend.probe()).pluginUpdatable).isFalse();

      // Nor does a restart load a copy that is off, or gone.
      for (final row in [
        {..._row('1.2.0'), 'runtime_status': 'disabled'},
        null,
      ]) {
        dashboard.hubRow = row;
        check((await backend.probe()).installedPluginVersion).equals('1.0.0');
      }

      // Not read is unknown, not none.
      dashboard.hubStatus = 500;
      final unread = await backend.probe();
      check(unread.isReady).isTrue();
      check(unread.installedPluginVersion).isNull();
      check(unread.pluginUpdatable).isTrue();

      final other = HermesDashboardPushBackend(
        client: _Dashboard(),
        profile: 'work',
        pluginRef: _pin,
      );
      check((await other.probe()).pluginUpdatable).isFalse();
    });

    // The dashboard runs its own profile's copy; the profile's gateway sends
    // with the one on that profile's disk.
    test("another profile's update is a command, by that profile's copy",
        () async {
      final other = HermesDashboardPushBackend(
        client: dashboard,
        profile: 'work',
        pluginRef: _pin,
      );
      for (final (name, row, older) in [
        ('older', _row('1.0.0'), true),
        ('as new', _row('1.2.0'), false),
        ('off', {..._row('1.0.0'), 'runtime_status': 'disabled'}, false),
        ('not there', null, false),
      ]) {
        dashboard.hubRow = row;
        final probe = await other.probe();
        check(because: name, probe.hermesUpdateCommand).equals(
          older
              ? "hermes -p 'work' plugins install"
                    ' cogwheel0/conduit-hermes-push --force --ref $_pin --enable'
              : null,
        );
        check(probe.pluginVersion).equals('1.0.0');
        check(probe.installedPluginVersion).isNull();
      }
      check(dashboard.calls)
          .contains('GET /api/dashboard/plugins/hub?profile=work');

      // The app updates the dashboard's own.
      dashboard.hubRow = _row('1.0.0');
      check((await backend.probe()).hermesUpdateCommand).isNull();
    });

    group('an automatic update', () {
      setUp(() {
        dashboard
          ..hubRow = _row('1.0.0')
          ..hubRowAfterInstall = _row('1.2.0');
      });

      test('reinstalls the pinned commit with force, and answers the version '
          'on disk after it, restarting nothing', () async {
        dashboard.gatewayIsRunning = true;
        check(await backend.updatePlugin('1.2.0', () => true)).equals('1.2.0');
        check(dashboard.calls).deepEquals([
          'GET /api/profiles/active',
          'GET /api/dashboard/plugins/hub',
          'POST /api/dashboard/agent-plugins/install',
          'GET /api/dashboard/plugins/hub',
        ]);
        check(dashboard.bodies.single as Map).deepEquals({
          'identifier': 'cogwheel0/conduit-hermes-push',
          'ref': _pin,
          'enable': true,
          'force': true,
        });
      });

      for (final (name, setUpServer) in <(String, void Function(_Dashboard))>[
        (
          'a plugin on disk that is no longer older: never a downgrade',
          (d) => d.hubRow = _row('1.3.0'),
        ),
        (
          'a plugin an admin disabled',
          (d) => d.hubRow = {..._row('1.0.0'), 'runtime_status': 'disabled'},
        ),
        (
          'a Hermes without profiles to ask about',
          (d) => d.profilesStatus = 404,
        ),
        (
          'a dashboard serving another profile',
          (d) => d.servedProfile = 'work',
        ),
        (
          'a dashboard that does not say which profile it serves',
          (d) => d.servedProfile = null,
        ),
        (
          'another carried version than the pin',
          (_) {},
        ),
      ]) {
        test('leaves it alone for $name', () async {
          setUpServer(dashboard);
          final carried = name.startsWith('another carried') ? '1.3.0' : '1.2.0';
          check(await backend.updatePlugin(carried, () => true)).isNull();
          check(dashboard.calls)
              .not((it) => it.contains('POST /api/dashboard/agent-plugins/install'));
        });
      }

      for (final (status, body, refused) in [
        (
          400,
          '{"detail":"Security scan blocked plugin install: dangerous verdict"}',
          true,
        ),
        (200, '{"ok":false,"consent_required":true,"delta":{}}', true),
        (400, '{"detail":"Clone failed: network unreachable"}', false),
      ]) {
        test('a $status answer $body is ${refused ? '' : 'not '}a refusal',
            () async {
          dashboard.installResponse = HermesDashboardResponse(status, body);
          final error = await _backendError(backend.updatePlugin('1.2.0', () => true));
          check(error.failure.detail == 'update_refused').equals(refused);
        });
      }

      test('asks last whether it may write', () async {
        List<String>? before;
        final answer = await backend.updatePlugin('1.2.0', () {
          before = [...dashboard.calls];
          return false;
        });
        check(answer).isNull();
        check(before).isNotNull().deepEquals([
          'GET /api/profiles/active',
          'GET /api/dashboard/plugins/hub',
        ]);
        check(dashboard.calls).deepEquals(before!);
      });

      for (final (name, setUpServer) in <(String, void Function(_Dashboard))>[
        ('the profile', (d) => d.profilesStatus = 502),
        ("the plugin's row", (d) => d.hubStatus = 502),
      ]) {
        test('fails, to be tried again, when $name cannot be read', () async {
          setUpServer(dashboard);
          final error = await _backendError(
            backend.updatePlugin('1.2.0', () => true),
          );
          check(error.failure.detail).equals('502');
          check(dashboard.bodies).isEmpty();
        });
      }

      test('one the disk does not show is not confirmed', () async {
        dashboard.hubRowAfterInstall = _row('1.0.0');
        final error = await _backendError(backend.updatePlugin('1.2.0', () => true));
        check(error.failure.detail).equals('not_confirmed');
      });
    });

    test('install enables a plugin that is already there', () async {
      dashboard.hubRow = {'name': 'conduit', 'runtime_status': 'inactive'};
      await backend.install();
      check(dashboard.calls).deepEquals([
        'GET /api/dashboard/plugins/hub',
        'POST /api/dashboard/agent-plugins/conduit/enable',
      ]);
    });

    test("a caution scan is the user's to see", () async {
      dashboard.installResponse = const HermesDashboardResponse(
        400,
        '{"detail":"Plugin scan returned caution: network access"}',
      );
      final error = await _backendError(backend.install());
      check(error.failure).equals(
        const PushFailure(
          PushFailureReason.installFailed,
          detail: 'Plugin scan returned caution: network access',
        ),
      );
      check(dashboard.calls)
          .not((it) => it.contains('POST /api/gateway/restart?profile=default'));
    });

    for (final (name, body) in [
      ('a caution verdict', '{"ok":false,"scan_verdict":"caution"}'),
      ('a consent request', '{"consent_required":true,"capabilities":[]}'),
      ('an install left disabled', '{"ok":true,"enabled":false}'),
      ('no ok at all', '{"plugin_name":"conduit"}'),
      ('an empty body', ''),
    ]) {
      test('a 2xx with $name is not an install', () async {
        dashboard.installResponse = HermesDashboardResponse(200, body);
        final error = await _backendError(backend.install());
        check(error.failure.reason).equals(PushFailureReason.installFailed);
        check(error.failure.detail).isNotNull().isNotEmpty();
        check(dashboard.calls)
            .not((it) => it.contains('POST /api/gateway/restart?profile=default'));
      });
    }

    test('a caution verdict names itself', () async {
      dashboard.installResponse = const HermesDashboardResponse(
        200,
        '{"ok":false,"scan_verdict":"caution"}',
      );
      final error = await _backendError(backend.install());
      check(error.failure.detail).equals('scan_caution');
    });

    test('an enable that did not happen is a failure', () async {
      dashboard.hubRow = {'name': 'conduit', 'runtime_status': 'inactive'};
      dashboard.enableResponse = const HermesDashboardResponse(
        200,
        '{"consent_required":true}',
      );
      final error = await _backendError(backend.install());
      check(error.failure.detail).equals('consent_required');
    });
  });
}

const String _pin = '0123456789abcdef0123456789abcdef01234567';

const HermesDashboardResponse _unmounted = HermesDashboardResponse(
  404,
  '{"detail":"No such API endpoint: /api/plugins/conduit/v1/hello"}',
);

Future<PushBackendException> _backendError(Future<Object?> future) async {
  try {
    await future;
  } on PushBackendException catch (error) {
    return error;
  }
  throw StateError('expected a PushBackendException');
}

/// The plugin's hub row, enabled, with [version] on disk.
Map<String, Object?> _row(String version) => {
  'name': 'conduit',
  'version': version,
  'runtime_status': 'enabled',
};

final class _Gateway implements HttpClientAdapter {
  String pluginVersion = '1.0.0';
  final requests = <RequestOptions>[];
  final bodies = <Map<String, dynamic>>[];
  int status = 200;
  String? code;
  String? plainBody;
  bool offline = false;
  int pushStatus = 201;
  String? opError;
  List<String> sids = const [];

  /// What `/health` answers with, and whether its request was cancelled.
  int healthStatus = 200;
  bool healthCancelled = false;

  /// Whether `/health` sends its body a byte a second, without end.
  bool healthTrickles = false;

  /// Whether an op's answer comes a byte a second, without end, and whether
  /// its request was cancelled.
  bool opTrickles = false;
  bool opCancelled = false;

  List<String> get ops => [for (final body in bodies) body['op'] as String];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (offline) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }
    if (options.method == 'GET' && options.path.endsWith('/health')) {
      unawaited(cancelFuture?.then((_) => healthCancelled = true));
      if (healthTrickles) {
        Stream<Uint8List> body() async* {
          while (!healthCancelled) {
            await Future<void>.delayed(const Duration(seconds: 1));
            yield Uint8List.fromList(' '.codeUnits);
          }
        }

        return ResponseBody(body(), 200);
      }
      return _json({'status': 'ok', 'version': '0.21.6'}, healthStatus);
    }
    final body = jsonDecode(options.data as String) as Map<String, dynamic>;
    bodies.add(body);
    if (opTrickles) {
      unawaited(cancelFuture?.then((_) => opCancelled = true));
      Stream<Uint8List> trickle() async* {
        while (!opCancelled) {
          await Future<void>.delayed(const Duration(seconds: 1));
          yield Uint8List.fromList(' '.codeUnits);
        }
      }

      return ResponseBody(trickle(), 200);
    }
    if (plainBody != null) return ResponseBody.fromString(plainBody!, status);
    if (status != 200) {
      return _json({
        'error': {
          'message': 'x',
          'type': 'invalid_request_error',
          'code': code,
        },
      }, status);
    }
    if (opError != null) return _json({'ok': false, 'error': opError});
    return _json(switch (body['op']) {
      'hello' => {
        'ok': true,
        'plugin': 'conduit',
        'version': pluginVersion,
        'proto': 1,
      },
      'test' => {'ok': true, 'push_status': pushStatus},
      'list' => {'ok': true, 'sids': sids},
      _ => {'ok': true},
    });
  }

  ResponseBody _json(Object body, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  void close({bool force = false}) {}
}

final class _Dashboard implements HermesDashboardClient {
  final calls = <String>[];
  final bodies = <Object?>[];
  HermesDashboardResponse hello = const HermesDashboardResponse(
    200,
    '{"ok":true,"plugin":"conduit","version":"1.0.0","proto":1}',
  );
  Map<String, Object?>? hubRow;
  int hubStatus = 200;
  bool signedOut = false;
  bool unavailable = false;
  bool gatewayIsRunning = false;

  /// The path whose request runs into its session's deadline.
  String? timesOut;

  /// The profile `/api/profiles/active` says the dashboard serves.
  String? servedProfile = 'default';
  int profilesStatus = 200;

  /// The hub row once an install went through.
  Map<String, Object?>? hubRowAfterInstall;


  /// Whether `/api/status` never answers.
  bool statusHangs = false;
  HermesDashboardResponse installResponse = const HermesDashboardResponse(
    200,
    '{"ok":true,"plugin_name":"conduit","enabled":true}',
  );
  HermesDashboardResponse enableResponse = const HermesDashboardResponse(
    200,
    '{"ok":true}',
  );

  @override
  Future<HermesDashboardResponse> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) async {
    if (signedOut) throw StateError('Hermes sign-in is required.');
    if (unavailable) {
      throw HermesDashboardUnavailable('No safe way to add the headers here.');
    }
    final suffix = query == null || query.isEmpty
        ? ''
        : '?${query.entries.map((e) => '${e.key}=${e.value}').join('&')}';
    if (beforeSend?.call() == false) {
      throw const HermesDashboardRequestWithdrawn();
    }
    calls.add('$method $path$suffix');
    if (path == timesOut) throw TimeoutException('deadline');
    if (body != null) bodies.add(body);
    if (statusHangs && path == '/api/status') {
      return Completer<HermesDashboardResponse>().future;
    }
    if (path == '/api/dashboard/agent-plugins/install' &&
        installResponse.ok &&
        hubRowAfterInstall != null) {
      hubRow = hubRowAfterInstall;
    }
    return switch (path) {
      '/api/profiles/active' => HermesDashboardResponse(
        profilesStatus,
        jsonEncode({'active': 'default', 'current': ?servedProfile}),
      ),
      '/api/plugins/conduit/v1/hello' => hello,
      '/api/status' => const HermesDashboardResponse(
        200,
        '{"version":"0.21.6","auth_required":true}',
      ),
      '/api/dashboard/plugins/hub' => HermesDashboardResponse(
        hubStatus,
        jsonEncode({
          'plugins': [?hubRow],
        }),
      ),
      '/api/dashboard/agent-plugins/install' => installResponse,
      '/api/dashboard/agent-plugins/conduit/enable' => enableResponse,
      _ => const HermesDashboardResponse(200, '{"ok":true}'),
    };
  }

  @override
  Future<bool> gatewayRunning() async => gatewayIsRunning;

  @override
  void close() {}
}
