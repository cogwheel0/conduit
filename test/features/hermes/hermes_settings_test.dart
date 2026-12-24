import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/controllers/hermes_connection_controller.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _messages = HermesConnectionMessages(
  connecting: 'Connecting',
  connected: 'Connected',
  saved: 'Saved',
  unreachable: 'Could not connect',
  tailscaleAlwaysNotConnected: 'Tailscale is not connected',
  tailscaleAlwaysNotInBuild: 'Tailscale is not in this build',
  tailscaleAlwaysNoRoute: 'no route',
  savedServersUnread: 'the list could not be read',
  persistenceFailed: 'Could not save',
  activationFailed: 'Could not activate',
);

void main() {
  test('plaintext HTTP is accepted for any Hermes host', () {
    check(HermesConfig.connectionOrigin('http://api.example.com:8642'))
        .equals('http://api.example.com:8642');
    check(HermesConfig.connectionOrigin('http://192.168.1.10:8642'))
        .equals('http://192.168.1.10:8642');
    check(HermesConfig.connectionOrigin('https://api.example.com:8642'))
        .equals('https://api.example.com:8642');
    check(HermesConfig.connectionOrigin('ftp://api.example.com')).isNull();
    check(
      const HermesConfig(
        enabled: true,
        baseUrl: 'http://api.example.com:8642',
        apiKey: 'persisted-secret',
      ).isUsable,
    ).isTrue();
  });

  test('a server URL too long to save is invalid', () {
    final controller = _configuredController(_FakeHermesConnectionGateway());
    addTearDown(controller.dispose);
    controller.url.text = 'https://hermes.example/${'a' * 2100}';

    check(controller.draftIsUsable(const HermesConfig())).isFalse();
  });

  test('custom access headers reach the server in Responses mode', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = Completer<HttpHeaders>();
    server.listen((request) async {
      if (!received.isCompleted) received.complete(request.headers);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{}');
      await request.response.close();
    });

    final service = HermesApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        apiKey: 'secret-key',
        desktopCredentials: HermesDesktopCredentials(
          accessHeaders: const {'CF-Access-Client-Id': 'client-id'},
        ),
      ),
    );
    addTearDown(service.close);
    await service.getCapabilities();

    final headers = await received.future;
    check(headers.value('cf-access-client-id')).equals('client-id');
    check(headers.value(HttpHeaders.authorizationHeader))
        .equals('Bearer secret-key');
  });

  test(
    'connection test probes a valid draft while Hermes is disabled',
    () async {
      const disabledDraft = HermesConfig(
        enabled: false,
        baseUrl: 'https://hermes.example/v1',
        apiKey: 'secret-key',
      );
      HermesConfig? received;

      final result = await testHermesDraftConnection(
        disabledDraft,
        probe: (config) async {
          received = config;
          return true;
        },
      );

      check(result).isTrue();
      check(disabledDraft.enabled).isFalse();
      check(received).isNotNull();
      check(received!.enabled).isTrue();
      check(received!.isUsable).isTrue();
    },
  );

  test(
    'connection test verifies authenticated capabilities and toolsets',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.path);
        check(request.headers.value(HttpHeaders.authorizationHeader))
            .equals('Bearer secret-key');
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          request.uri.path == '/v1/toolsets' ? '[]' : '{}',
        );
        await request.response.close();
      });

      final connected = await testHermesDraftConnection(
        HermesConfig(
          enabled: false,
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: 'secret-key',
        ),
      );

      check(connected).isTrue();
      check(requests).deepEquals(<String>['/v1/capabilities', '/v1/toolsets']);
    },
  );

  test('connection controller builds an origin-safe immutable draft', () {
    const saved = HermesConfig(
      enabled: true,
      baseUrl: 'https://one.example/v1',
      apiKey: 'old-key',
      sessionKey: 'old-memory',
    );
    final controller = HermesConnectionController(
      initialConfig: saved,
      gateway: _FakeHermesConnectionGateway(),
    );
    addTearDown(controller.dispose);
    controller.url.text = ' https://two.example/v1 ';
    controller.apiKey.text = 'new-key';
    controller.markApiKeyChanged();
    controller.setMode(HermesBackendMode.desktopGateway);
    controller.setDesktopProfile('work');

    final draft = controller.buildDraft(saved);

    check(saved.baseUrl).equals('https://one.example/v1');
    check(saved.apiKey).equals('old-key');
    check(saved.sessionKey).equals('old-memory');
    check(draft.config.enabled).isTrue();
    check(draft.config.baseUrl).equals('https://two.example/v1');
    check(draft.config.apiKey).equals('new-key');
    check(draft.config.sessionKey).isNull();
    check(draft.config.desktopProfile).equals('work');
    check(draft.apiKeyChanged).isTrue();
    check(draft.sessionKeyChanged).isTrue();
  });

  test('origin change does not carry access headers to the new server', () {
    final saved = HermesConfig(
      enabled: true,
      baseUrl: 'https://one.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(
        accessHeaders: {'CF-Access-Client-Secret': 'old-origin-secret'},
      ),
    );
    final controller = HermesConnectionController(
      initialConfig: saved,
      gateway: _FakeHermesConnectionGateway(),
    );
    addTearDown(controller.dispose);
    controller.url.text = 'https://two.example';
    controller.markUrlChanged();

    check(controller.buildDraft(saved).config.accessHeaders).isEmpty();

    controller.setAccessHeader('X-New-Origin', 'new-origin-secret');
    check(controller.buildDraft(saved).config.accessHeaders)
        .deepEquals({'X-New-Origin': 'new-origin-secret'});
    check(controller.draftIsUsable(saved)).isFalse();

    check(controller.answerAccessHeader('CF-Access-Client-Secret', 'new\u0001'))
        .isNotNull();
    check(controller.draftIsUsable(saved)).isFalse();
    controller.answerAccessHeader('CF-Access-Client-Secret', 'new-secret');
    check(controller.draftIsUsable(saved)).isTrue();
    check(controller.buildDraft(saved).config.accessHeaders).deepEquals({
      'CF-Access-Client-Secret': 'new-secret',
      'X-New-Origin': 'new-origin-secret',
    });

    controller.url.text = 'https://one.example';
    controller.markUrlChanged();
    check(controller.buildDraft(saved).config.accessHeaders)
        .deepEquals({'CF-Access-Client-Secret': 'old-origin-secret'});

    controller.url.text = 'https://three.example';
    controller.markUrlChanged();
    check(controller.buildDraft(saved).config.accessHeaders).isEmpty();
    check(controller.form.askedHeaders)
        .deepEquals(['CF-Access-Client-Secret', 'X-New-Origin']);

    // The exact name takes a value; another spelling of it is a second one.
    check(controller.setAccessHeader('cf-access-client-secret', 'other'))
        .isNotNull();
    controller.setDesktopAuthKind(HermesDesktopAuthKind.nativePkce);
    controller.answerAccessHeader('CF-Access-Client-Secret', 'third-secret');
    check(
      controller.desktopAuthKind,
      because: 'it can send no headers',
    ).equals(HermesDesktopAuthKind.dashboardCookie);
  });

  test('a new connection keeps its key while its address is corrected, and '
      'is for the address it was saved with from then on', () async {
    final controller = HermesConnectionController(
      initialConfig: const HermesConfig(),
      gateway: _FakeHermesConnectionGateway(),
    );
    addTearDown(controller.dispose);
    void address(String url) {
      controller.url.text = url;
      controller.markUrlChanged();
    }

    address('http://127.0.0.1:8643');
    controller.apiKey.text = 'typed-key';
    controller.markApiKeyChanged();
    controller.setAccessHeader('X-Gate', 'typed-gate');
    await controller.testConnection(
      saved: const HermesConfig(),
      messages: _messages,
    );
    address('http://127.0.0.1:8642');
    check(controller.apiKey.text).equals('typed-key');
    final draft = controller.buildDraft(const HermesConfig()).config;
    check(draft.apiKey).equals('typed-key');
    check(draft.accessHeaders).deepEquals({'X-Gate': 'typed-gate'});

    check(await controller.save(const HermesConfig(), messages: _messages))
        .isTrue();
    check(controller.serverChanged).isFalse();
    address('http://127.0.0.1:8643');
    check(controller.serverChanged).isTrue();
    check(controller.shownIssue(draft)).isNotNull();
    check(controller.form.askedHeaders).deepEquals(['X-Gate']);
  });

  test('a key goes only to the server it was typed for', () async {
    final gateway = _FakeHermesConnectionGateway();
    final saved = HermesConfig(
      enabled: true,
      connectionId: 'c1',
      baseUrl: 'https://one.example',
      apiKey: 'saved-key',
    );
    final controller = HermesConnectionController(
      initialConfig: saved,
      gateway: gateway,
    );
    addTearDown(controller.dispose);
    String? keyAt(String url, [String? typed]) {
      controller.url.text = url;
      controller.markUrlChanged();
      if (typed != null) {
        controller.apiKey.text = typed;
        controller.markApiKeyChanged();
      }
      return controller.buildDraft(saved).config.apiKey;
    }

    check(keyAt('https://two.example', 'two-key')).equals('two-key');
    check(keyAt('https://three.example')).isNull();
    check(controller.apiKey.text).isEmpty();
    check(controller.shownIssue(saved)).isNotNull();
    check(keyAt('https://one.example')).equals('saved-key');
    check(keyAt('https://two.example')).equals('two-key');
    check(controller.apiKey.text).equals('two-key');
  });

  test('saved headers become the baseline for a later origin change', () async {
    final gateway = _FakeHermesConnectionGateway();
    var saved = HermesConfig(
      enabled: true,
      baseUrl: 'https://one.example',
      mode: HermesBackendMode.desktopGateway,
    );
    final controller = HermesConnectionController(
      initialConfig: saved,
      gateway: gateway,
    );
    addTearDown(controller.dispose);
    controller.setAccessHeader('X-One', 'one-secret');
    check(await controller.save(saved, messages: _messages)).isTrue();
    saved = gateway.persistedDraft!.config;

    controller.url.text = 'https://two.example';
    controller.markUrlChanged();
    controller.setAccessHeader('X-Two', 'two-secret');
    check(controller.form.askedHeaders).deepEquals(['X-One']);

    check(controller.buildDraft(saved).config.accessHeaders)
        .deepEquals({'X-Two': 'two-secret'});
  });

  test('activation failure is one typed onboarding result', () async {
    final gateway = _FakeHermesConnectionGateway(
      onActivate: () async => throw StateError('secure storage unavailable'),
    );
    final controller = _configuredController(gateway);
    addTearDown(controller.dispose);

    final result = await controller.finishOnboarding(
      saved: const HermesConfig(),
      messages: _messages,
    );

    check(result.outcome).equals(HermesConnectionOutcome.activationFailed);
    check(result.error).isA<StateError>();
    check(gateway.calls).deepEquals(['probe', 'persist', 'activate']);
    check(controller.attempt.message).equals('Could not activate');
  });

  test(
    'failed onboarding probe performs no persistence or activation',
    () async {
      final gateway = _FakeHermesConnectionGateway(probeResult: false);
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      final result = await controller.finishOnboarding(
        saved: const HermesConfig(),
        messages: _messages,
      );

      check(result.outcome).equals(HermesConnectionOutcome.unreachable);
      check(gateway.calls).deepEquals(['probe']);
    },
  );

  test(
    'successful onboarding preserves probe-to-activation ordering',
    () async {
      final gateway = _FakeHermesConnectionGateway();
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      final result = await controller.finishOnboarding(
        saved: const HermesConfig(),
        messages: _messages,
      );

      check(result.outcome).equals(HermesConnectionOutcome.success);
      check(gateway.calls).deepEquals(['probe', 'persist', 'activate']);
      check(gateway.probedDraft).isNotNull();
      check(gateway.persistedDraft).isNotNull();
      check(identical(gateway.probedDraft, gateway.persistedDraft!.config))
          .isTrue();
    },
  );

  test(
    'persistence failure prevents activation and retains credentials',
    () async {
      final gateway = _FakeHermesConnectionGateway(
        onPersist: (_) async => throw StateError('write failed'),
      );
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      final result = await controller.finishOnboarding(
        saved: const HermesConfig(),
        messages: _messages,
      );

      check(result.outcome).equals(HermesConnectionOutcome.persistenceFailed);
      check(gateway.calls).deepEquals(['probe', 'persist']);
      check(controller.apiKey.text).equals('secret-key');
      check(controller.attempt.message).equals('Could not save');
      check(controller.validationIssue).isNull();
    },
  );

  test(
    'an in-flight probe can finish after the controller is disposed',
    () async {
      final probe = Completer<bool>();
      final gateway = _FakeHermesConnectionGateway(
        onProbe: (_) => probe.future,
      );
      final controller = _configuredController(gateway);

      final result = controller.testConnection(
        saved: const HermesConfig(),
        messages: _messages,
      );
      await Future<void>.delayed(Duration.zero);
      controller.dispose();
      probe.complete(true);

      check(await result).isTrue();
    },
  );

  test(
    'editing the draft invalidates an in-flight connection result',
    () async {
      final probe = Completer<bool>();
      final gateway = _FakeHermesConnectionGateway(
        onProbe: (_) => probe.future,
      );
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      final result = controller.testConnection(
        saved: const HermesConfig(),
        messages: _messages,
      );
      await Future<void>.delayed(Duration.zero);
      check(controller.operation).equals(HermesConnectionOperation.testing);

      controller.url.text = 'https://replacement.example/v1';
      controller.markUrlChanged();
      probe.complete(true);

      check(await result).isTrue();
      check(controller.operation).equals(HermesConnectionOperation.idle);
      check(controller.attempt.isVisible).isFalse();
      // The endpoint left behind is not asked for a name either.
      check(gateway.suggestedFor).isEmpty();
    },
  );

  test('successful save clears a stale connection-test result', () async {
    final controller = _configuredController(
      _FakeHermesConnectionGateway(probeResult: false),
    );
    addTearDown(controller.dispose);

    check(
      await controller.testConnection(
        saved: const HermesConfig(),
        messages: _messages,
      ),
    ).isFalse();
    check(controller.attempt.isVisible).isTrue();

    check(await controller.save(const HermesConfig(), messages: _messages))
        .isTrue();

    check(controller.operation).equals(HermesConnectionOperation.idle);
    check(controller.attempt.message).equals('Saved');
  });

  test(
    'external sign-in failure is presented by the connection controller',
    () {
      final controller = _configuredController(_FakeHermesConnectionGateway());
      addTearDown(controller.dispose);

      controller.reportFailure('Sign-in failed');

      check(controller.operation).equals(HermesConnectionOperation.idle);
      check(controller.attempt.message).equals('Sign-in failed');
    },
  );

  test(
    'disposed onboarding cannot persist or activate after a late probe',
    () async {
      final probe = Completer<bool>();
      final gateway = _FakeHermesConnectionGateway(
        onProbe: (_) => probe.future,
      );
      final controller = _configuredController(gateway);

      final result = controller.finishOnboarding(
        saved: const HermesConfig(),
        messages: _messages,
      );
      await Future<void>.delayed(Duration.zero);
      controller.dispose();
      probe.complete(true);

      check((await result).outcome).equals(HermesConnectionOutcome.ignored);
      check(gateway.calls).deepEquals(['probe']);
    },
  );

  test('cancelled onboarding still surfaces a rollback failure', () async {
    final commitStarted = Completer<void>();
    final releaseCommit = Completer<void>();
    final rollbackError = StateError('rollback failed');
    final gateway = _FakeHermesConnectionGateway(
      onCommit: (_, _) async {
        commitStarted.complete();
        await releaseCommit.future;
        throw HermesConnectionCommitException(
          stage: HermesConnectionCommitStage.rollback,
          error: const HermesConnectionCommitCancelled(),
          rollbackError: rollbackError,
        );
      },
    );
    final controller = _configuredController(gateway);
    addTearDown(controller.dispose);

    final result = controller.finishOnboarding(
      saved: const HermesConfig(),
      messages: _messages,
    );
    await commitStarted.future;
    controller.cancelPendingOnboarding();
    releaseCommit.complete();

    final failure = await result;
    check(failure.outcome).equals(HermesConnectionOutcome.activationFailed);
    check(failure.error).identicalTo(rollbackError);
    check(controller.operation).equals(HermesConnectionOperation.idle);
  });

  test(
    'a committed save can finish after the controller is disposed',
    () async {
      final persist = Completer<void>();
      final gateway = _FakeHermesConnectionGateway(
        onPersist: (_) => persist.future,
      );
      final controller = _configuredController(gateway);

      final result = controller.save(const HermesConfig(), messages: _messages);
      await Future<void>.delayed(Duration.zero);
      controller.dispose();
      persist.complete();

      check(await result).isTrue();
      check(gateway.calls).deepEquals(['persist']);
    },
  );

  test('onboarding commit compensates a partial activation', () async {
    final calls = <String>[];

    await check(
      runHermesOnboardingCommit(
        isCurrent: () => true,
        persist: () async => calls.add('persist'),
        enable: () async => calls.add('enable'),
        ensureSessionKey: () async {
          calls.add('session-key');
          throw StateError('secure storage unavailable');
        },
        selectBackend: () async => calls.add('select-backend'),
        rollback: () async => calls.add('rollback'),
      ),
    ).throws<HermesConnectionCommitException>((failure) {
      failure
          .has((value) => value.stage, 'stage')
          .equals(HermesConnectionCommitStage.activation);
      failure.has((value) => value.error, 'error').isA<StateError>();
    });

    check(calls).deepEquals(['persist', 'enable', 'session-key', 'rollback']);
  });

  for (final failedStep in <String>{
    'deactivate',
    'restore-connection',
    'restore-enabled',
    'restore-backend',
  }) {
    test(
      'onboarding rollback continues safely when $failedStep fails',
      () async {
        final calls = <String>[];
        var enableCall = 0;
        final injectedError = StateError('$failedStep failed');
        final expectedStep = switch (failedStep) {
          'deactivate' => HermesConnectionRollbackStep.deactivate,
          'restore-connection' =>
            HermesConnectionRollbackStep.restoreConnection,
          'restore-enabled' => HermesConnectionRollbackStep.restoreEnabled,
          'restore-backend' => HermesConnectionRollbackStep.restoreBackend,
          _ => throw StateError('unexpected test step'),
        };

        await check(
          runHermesOnboardingRollback(
            previousEnabled: true,
            setEnabled: (enabled) async {
              enableCall++;
              final step = enableCall == 1 ? 'deactivate' : 'restore-enabled';
              calls.add('$step:$enabled');
              if (failedStep == step) throw injectedError;
            },
            restoreConnection: () async {
              calls.add('restore-connection');
              if (failedStep == 'restore-connection') {
                throw injectedError;
              }
            },
            restoreBackend: () async {
              calls.add('restore-backend');
              if (failedStep == 'restore-backend') {
                throw injectedError;
              }
            },
          ),
        ).throws<HermesConnectionRollbackException>((failure) {
          failure.has((value) => value.failures, 'failures').length.equals(1);
          failure
              .has((value) => value.failures.single.step, 'step')
              .equals(expectedStep);
          failure
              .has((value) => value.failures.single.errorType, 'errorType')
              .equals(injectedError.runtimeType.toString());
        });

        check(calls).deepEquals(
          failedStep == 'restore-connection'
              ? ['deactivate:false', 'restore-connection', 'restore-backend']
              : [
                  'deactivate:false',
                  'restore-connection',
                  'restore-enabled:true',
                  'restore-backend',
                ],
        );
      },
    );
  }

  group('connection name', () {
    test('a successful test prefills the server-suggested name', () async {
      final gateway = _FakeHermesConnectionGateway(
        suggestedName: 'research-agent',
        persistedId: 'new-connection',
      );
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      check(
        await controller.testConnection(
          saved: const HermesConfig(),
          messages: _messages,
        ),
      ).isTrue();

      check(controller.name.text).equals('research-agent');
      check(controller.nameSource).equals(HermesConnectionNameSource.server);
      check(controller.attempt.isVisible).isTrue();
      final draft = controller.buildDraft(const HermesConfig());
      check(draft.config.name).equals('research-agent');
      check(draft.nameSource).equals(HermesConnectionNameSource.server);

      check(await controller.save(const HermesConfig(), messages: _messages))
          .isTrue();
      check(gateway.persistedDraft!.config.name).equals('research-agent');
      check(controller.connectionId).equals('new-connection');
    });

    test('a typed name is never replaced by a suggestion', () async {
      final gateway = _FakeHermesConnectionGateway(suggestedName: 'server');
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);
      controller.name.text = 'Home';
      controller.markNameChanged();

      await controller.testConnection(
        saved: const HermesConfig(),
        messages: _messages,
      );

      check(gateway.suggestedFor).isEmpty();
      check(controller.name.text).equals('Home');
      check(controller.buildDraft(const HermesConfig()).nameSource)
          .equals(HermesConnectionNameSource.user);
    });

    test('a failed test does not ask for a name', () async {
      final gateway = _FakeHermesConnectionGateway(
        probeResult: false,
        suggestedName: 'server',
      );
      final controller = _configuredController(gateway);
      addTearDown(controller.dispose);

      await controller.testConnection(
        saved: const HermesConfig(),
        messages: _messages,
      );

      check(gateway.suggestedFor).isEmpty();
      check(controller.name.text).isEmpty();
    });

    // The editor shows a connection's name as text, the host its URL gave
    // included. Saving names the connection after its new host, so the
    // field follows the URL as it is edited, until the user edits the name.
    test('a name the URL gave follows the URL until it is edited', () {
      const saved = HermesConfig(
        connectionId: 'saved',
        name: 'beta.example',
        baseUrl: 'https://beta.example',
        apiKey: 'key',
      );
      final controller = HermesConnectionController(
        initialConfig: saved,
        initialNameSource: HermesConnectionNameSource.derived,
        gateway: _FakeHermesConnectionGateway(),
      );
      addTearDown(controller.dispose);

      for (final typed in ['https://', 'https://gamma.example/v1']) {
        controller.url.text = typed;
        controller.markUrlChanged();
      }

      check(controller.name.text).equals('gamma.example');
      // Saved untouched, it is left to follow the URL there as well.
      final draft = controller.buildDraft(saved);
      check(draft.config.name).isNull();
      check(draft.nameSource).isNull();

      controller.name.text = 'gamma.example';
      controller.markNameChanged();
      controller.url.text = 'https://delta.example';
      controller.markUrlChanged();

      check(controller.name.text).equals('gamma.example');
      check(controller.buildDraft(saved).nameSource)
          .equals(HermesConnectionNameSource.user);
    });

    test('a name no URL gave does not follow it', () {
      for (final (name, source) in [
        ('beta.example', HermesConnectionNameSource.user),
        ('research-agent', HermesConnectionNameSource.server),
        (kHermesDefaultConnectionName, HermesConnectionNameSource.derived),
      ]) {
        final controller = HermesConnectionController(
          initialConfig: HermesConfig(
            connectionId: 'saved',
            name: name,
            baseUrl: 'https://beta.example',
            apiKey: 'key',
          ),
          initialNameSource: source,
          gateway: _FakeHermesConnectionGateway(),
        );
        addTearDown(controller.dispose);

        controller.url.text = 'https://gamma.example';
        controller.markUrlChanged();

        check(controller.name.text).equals(name);
      }
    });

    test('an unchanged name keeps the saved one', () {
      final controller = HermesConnectionController(
        initialConfig: const HermesConfig(
          connectionId: 'saved',
          name: 'Saved name',
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        gateway: _FakeHermesConnectionGateway(),
      );
      addTearDown(controller.dispose);

      final draft = controller.buildDraft(
        const HermesConfig(baseUrl: 'https://hermes.example', apiKey: 'key'),
      );
      check(draft.config.connectionId).equals('saved');
      check(draft.config.name).isNull();
      check(draft.nameSource).isNull();
    });
  });
}

HermesConnectionController _configuredController(
  HermesConnectionGateway gateway,
) {
  final controller = HermesConnectionController(
    initialConfig: const HermesConfig(),
    gateway: gateway,
  );
  controller.url.text = 'https://hermes.example/v1';
  controller.apiKey.text = 'secret-key';
  controller.markApiKeyChanged();
  return controller;
}

final class _FakeHermesConnectionGateway implements HermesConnectionGateway {
  _FakeHermesConnectionGateway({
    this.probeResult = true,
    this.onProbe,
    this.onPersist,
    this.onActivate,
    this.onCommit,
    this.suggestedName,
    this.persistedId,
  });

  final bool probeResult;
  final String? suggestedName;
  final String? persistedId;
  final List<HermesConfig> suggestedFor = [];
  final Future<bool> Function(HermesConfig draft)? onProbe;
  final Future<void> Function(HermesConnectionDraft draft)? onPersist;
  final Future<void> Function()? onActivate;
  final Future<void> Function(
    HermesConnectionDraft draft,
    bool Function() isCurrent,
  )?
  onCommit;
  final List<String> calls = [];
  HermesConfig? probedDraft;
  HermesConnectionDraft? persistedDraft;

  @override
  Future<bool> probe(HermesConfig draft) async {
    calls.add('probe');
    probedDraft = draft;
    if (onProbe case final callback?) return callback(draft);
    return probeResult;
  }

  @override
  Future<String?> persist(HermesConnectionDraft draft) async {
    calls.add('persist');
    persistedDraft = draft;
    await onPersist?.call(draft);
    return draft.config.connectionId ?? persistedId;
  }

  @override
  Future<String?> suggestDisplayName(HermesConfig draft) async {
    suggestedFor.add(draft);
    return suggestedName;
  }

  @override
  Future<void> commitOnboarding(
    HermesConnectionDraft draft, {
    required bool Function() isCurrent,
  }) async {
    if (onCommit case final callback?) {
      await callback(draft, isCurrent);
      return;
    }
    try {
      await runHermesOnboardingCommit(
        isCurrent: isCurrent,
        persist: () async {
          await persist(draft);
        },
        enable: () async {},
        ensureSessionKey: () async => 'session-key',
        selectBackend: () async {
          calls.add('activate');
          await onActivate?.call();
        },
        rollback: () async {},
      );
    } on HermesConnectionCommitException {
      rethrow;
    }
  }
}
