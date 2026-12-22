@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// The first run's Hermes form, at an address where credentials would travel
/// unencrypted: it asks as the Settings editor does, by the same refusal,
/// and the consent goes through the editor's own requests.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late HermesService hermes;
  late HermesAdminService admin;

  setUp(() async {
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

  /// The editor's save, once the user agreed for [url].
  Future<void> agree(String url, {String? id}) => admin.saveConnection(
    HermesConnectionEdit(
      id: id,
      baseUrl: url,
      mode: 'desktop',
      desktopAuthKind: 'nativePkce',
      allowPlainHttp: true,
    ),
  );

  test('Connect asks for the consent, saves nothing without it, and goes on '
      'once it is given, for that address alone', () async {
    await expectLater(hermes.saveSettings(gateway), asksConsent);
    expect((await admin.connections()).connections, isEmpty);
    expect((await hermes.settings()).enabled, isFalse);

    await agree(gateway.baseUrl);
    final saved = await hermes.saveSettings(gateway);
    expect(saved.enabled, isTrue);
    expect(saved.baseUrl, gateway.baseUrl);
    expect((await admin.connections()).connections, hasLength(1));

    for (final other in [
      'http://greenhouse.invalid:9121',
      'http://potting-shed.invalid:9120',
    ]) {
      await expectLater(
        hermes.saveSettings(gateway.copyWith(baseUrl: other)),
        asksConsent,
        reason: other,
      );
    }
    expect((await hermes.settings()).baseUrl, gateway.baseUrl);
  });

  test('a connection already saved keeps its place when the first run gives '
      'it a plain address', () async {
    await hermes.saveSettings(
      gateway.copyWith(baseUrl: 'https://greenhouse.invalid', onboarding: false),
    );
    final id = (await admin.connections()).activeId;
    await expectLater(hermes.saveSettings(gateway), asksConsent);
    await agree(gateway.baseUrl, id: id);
    await hermes.saveSettings(gateway);
    final list = await admin.connections();
    expect(list.activeId, id);
    expect(list.connections.single.baseUrl, gateway.baseUrl);
  });

  test('Test sends no key over plain HTTP without the consent', () async {
    const server = HermesSettingsEdit(
      baseUrl: 'http://greenhouse.invalid:8642',
      apiKey: 'an-invented-key',
      onboarding: true,
    );
    await expectLater(hermes.test(server), asksConsent);
    // A gateway is only asked for its public status: nothing to agree to.
    expect((await hermes.test(gateway)).reason, 'unreachable');
    // On this device, nothing leaves it.
    expect(
      (await hermes.test(server.copyWith(baseUrl: 'http://127.0.0.1:1'))).ok,
      isFalse,
    );
    expect(runtime.container.read(hermesConfigProvider).baseUrl, isEmpty);
  });
}
