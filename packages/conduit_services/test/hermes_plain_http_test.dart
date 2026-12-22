@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PreferredBackend, preferredBackendProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/dials.dart';

/// The first run's Hermes form, at an address where credentials would travel
/// unencrypted: it asks as the Settings editor does, by the same refusal,
/// and sends its one request again with the consent.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late HermesService hermes;
  late HermesAdminService admin;
  late Dials dials;

  setUp(() async {
    dials = Dials();
    temporary = Directory.systemTemp.createTempSync('hermes-plain-http-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    hermes = HermesService(runtime.container, events: EventBus());
    addTearDown(hermes.dispose);
    admin = HermesAdminService(runtime.container, hermes: hermes);
    addTearDown(() async {
      // Saved connections outlive a runtime (the process's secure storage).
      for (final c in (await admin.connections()).connections) {
        await admin.deleteConnection(c.id);
      }
      await admin.setEnabled(false);
      admin.dispose();
    });
  });

  const gateway = HermesSettingsEdit(
    baseUrl: 'http://greenhouse.invalid:9120',
    mode: 'desktop',
    desktopAuthKind: 'nativePkce',
    onboarding: true,
  );
  final asksConsent = throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
        .having((e) => e.args['reason'], 'reason', 'plainHttpConsent'),
  );
  HermesSettingsEdit agreed(HermesSettingsEdit edit) =>
      edit.copyWith(allowPlainHttp: true);

  /// [run], with every connection noted and none made.
  Future<T> call<T>(Future<T> Function() run) =>
      HttpOverrides.runZoned(run, createHttpClient: dials.createHttpClient);

  test('Connect asks for the consent, saves nothing without it, and goes on '
      'once it is given, for that address alone', () async {
    await expectLater(call(() => hermes.saveSettings(gateway)), asksConsent);
    expect(dials.dialed, isEmpty);
    expect((await admin.connections()).connections, isEmpty);
    expect((await hermes.settings()).enabled, isFalse);

    final saved = await call(() => hermes.saveSettings(agreed(gateway)));
    expect(saved.enabled, isTrue);
    expect(saved.baseUrl, gateway.baseUrl);
    expect((await admin.connections()).connections, hasLength(1));
    // Kept with the connection: it is not asked about again.
    await call(() => hermes.saveSettings(gateway));

    for (final other in [
      'http://greenhouse.invalid:9121',
      'http://potting-shed.invalid:9120',
    ]) {
      await expectLater(
        call(() => hermes.saveSettings(gateway.copyWith(baseUrl: other))),
        asksConsent,
        reason: other,
      );
    }
    expect((await hermes.settings()).baseUrl, gateway.baseUrl);
  });

  test('a Connect that fails after the consent leaves nothing behind',
      () async {
    await expectLater(
      call(
        () => hermes.saveSettings(
          agreed(gateway).copyWith(desktopProfile: '../work'),
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    expect((await admin.connections()).connections, isEmpty);
    expect((await hermes.settings()).enabled, isFalse);
    expect(
      runtime.container.read(preferredBackendProvider),
      PreferredBackend.unset,
    );
  });

  test('the first run edits the connection it has, named after the '
      'address as before', () async {
    final first = await admin.saveConnection(
      const HermesConnectionEdit(
        baseUrl: 'https://potting-shed.invalid',
        mode: 'desktop',
        desktopAuthKind: 'nativePkce',
      ),
    );
    expect(first.connections.single.name, 'potting-shed.invalid');
    for (final host in ['greenhouse', 'cold-frame']) {
      await call(
        () => hermes.saveSettings(
          agreed(gateway).copyWith(baseUrl: 'http://$host.invalid:9120'),
        ),
      );
      final list = await admin.connections();
      expect(list.activeId, first.activeId);
      expect(list.connections.single.name, contains('$host.invalid'));
    }
  });

  group('Test', () {
    const server = HermesSettingsEdit(
      baseUrl: 'http://greenhouse.invalid:8642',
      apiKey: 'an-invented-key',
      onboarding: true,
    );

    test('sends no key over plain HTTP without the consent, and keeps none',
        () async {
      await expectLater(call(() => hermes.test(server)), asksConsent);
      expect(dials.dialed, isEmpty);
      // Agreed to, for this one test.
      expect((await call(() => hermes.test(agreed(server)))).ok, isFalse);
      expect(dials.dialed, ['greenhouse.invalid']);
      await expectLater(call(() => hermes.test(server)), asksConsent);
      expect(dials.dialed, hasLength(1));
      expect((await admin.connections()).connections, isEmpty);
    });

    test('asks as the phone does: without a key too, and never for this '
        'device', () async {
      for (final (name, edit) in [
        ('a gateway', gateway),
        ('an API server without a key', server.copyWith(apiKey: null)),
      ]) {
        dials.dialed.clear();
        await expectLater(
          call(() => hermes.test(edit)),
          asksConsent,
          reason: name,
        );
        expect(dials.dialed, isEmpty, reason: name);
        final result = await call(() => hermes.test(agreed(edit)));
        expect(result.reason, 'unreachable', reason: name);
        expect(dials.dialed, hasLength(1), reason: name);
      }
      dials.dialed.clear();
      final result = await call(
        () => hermes.test(server.copyWith(baseUrl: 'http://127.0.0.1:8642')),
      );
      expect(result.reason, 'unreachable');
      expect(dials.dialed, hasLength(1));
    });

    test('uses a saved key only for the same endpoint, agreed or not',
        () async {
      await call(() => hermes.saveSettings(agreed(server)));
      // Another path of the same host and port: not the saved key's server.
      final other = server.copyWith(
        baseUrl: 'http://greenhouse.invalid:8642/other',
        apiKey: null,
      );
      final keys = <String?>[];
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => local.close(force: true));
      local.listen((request) async {
        keys.add(request.headers.value('authorization'));
        request.response.statusCode = 401;
        await request.response.close();
      });
      dials.server = local;
      for (final edit in [other, agreed(other)]) {
        keys.clear();
        await call(() => hermes.test(edit));
        expect(keys, [null], reason: '${edit.allowPlainHttp}');
      }
      keys.clear();
      await call(() => hermes.test(server.copyWith(apiKey: null)));
      expect(keys, ['Bearer an-invented-key']);
    });
  });
}
