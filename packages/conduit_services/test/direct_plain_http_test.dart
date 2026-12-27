@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/dials.dart';

/// `direct.test` and `direct.save` send a key or headers to a server
/// unencrypted only once the user agreed: the window asks, by the same
/// refusal as for Hermes, and sends its request again with the consent.
void main() {
  late CoreRuntime runtime;
  late DirectService direct;
  late Dials dials;

  setUp(() async {
    dials = Dials();
    final temporary = Directory.systemTemp.createTempSync('direct-plain-http');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    direct = DirectService(runtime.container);
    addTearDown(() async {
      // Saved connections outlive a runtime (the process's secure storage).
      for (final c in (await direct.list()).connections) {
        await direct.remove(c.id);
      }
    });
  });

  const server = DirectConnectionEdit(
    name: 'Greenhouse',
    kind: DirectKind.openai,
    baseUrl: 'http://greenhouse.invalid:8080/v1',
    apiKey: 'an-invented-key',
    // Saved without its models being asked for.
    enabled: false,
  );
  final asksConsent = throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
        .having((e) => e.args['reason'], 'reason', 'plainHttpConsent'),
  );
  DirectConnectionEdit agreed(DirectConnectionEdit edit) =>
      edit.copyWith(allowPlainHttp: true);

  /// [run], with every connection noted and none made.
  Future<T> call<T>(Future<T> Function() run) =>
      HttpOverrides.runZoned(run, createHttpClient: dials.createHttpClient);

  test('Test and Save ask first, and send and keep nothing without a yes',
      () async {
    for (final (name, edit) in [
      ('a key', server),
      (
        'a header alone',
        server.copyWith(apiKey: null, customHeaders: {'X-Team': 'invented'}),
      ),
    ]) {
      await expectLater(call(() => direct.test(edit)), asksConsent,
          reason: name);
      await expectLater(call(() => direct.save(edit)), asksConsent,
          reason: name);
      expect(dials.dialed, isEmpty, reason: name);
      expect((await direct.list()).connections, isEmpty, reason: name);
    }
    expect((await call(() => direct.test(agreed(server)))).reachable, isFalse);
    expect(dials.dialed, contains('greenhouse.invalid'));
    // A yes to Test is not kept by the daemon.
    await expectLater(call(() => direct.save(server)), asksConsent);
  });

  test('a saved connection is asked about for another server, or once it '
      'gets its first key', () async {
    final keyless = server.copyWith(apiKey: null);
    final id = (await call(() => direct.save(keyless))).savedId!;
    final saved = server.copyWith(id: id);
    await expectLater(call(() => direct.save(saved)), asksConsent);
    await call(() => direct.save(agreed(saved)));

    // Kept with the connection: a rename, a new key or path asks nothing.
    await call(() => direct.save(saved.copyWith(apiKey: null, name: 'Other')));
    await call(
      () => direct.save(
        saved.copyWith(baseUrl: 'http://greenhouse.invalid:8080/v2'),
      ),
    );
    for (final other in [
      'http://greenhouse.invalid:8081/v1',
      'http://potting-shed.invalid:8080/v1',
    ]) {
      final moved = saved.copyWith(baseUrl: other);
      await expectLater(call(() => direct.save(moved)), asksConsent,
          reason: other);
      await expectLater(call(() => direct.test(moved)), asksConsent,
          reason: other);
    }
    // The saved key stays behind, so nothing would go unencrypted.
    await call(
      () => direct.test(
        saved.copyWith(
          apiKey: null,
          baseUrl: 'http://potting-shed.invalid:8080/v1',
        ),
      ),
    );
  });

  test('this computer and https are not asked about', () async {
    for (final address in [
      'http://127.0.0.1:8080/v1',
      'http://localhost:11434',
      'https://greenhouse.invalid/v1',
    ]) {
      final edit = server.copyWith(baseUrl: address);
      expect((await call(() => direct.test(edit))).reachable, isFalse);
      await call(() => direct.save(edit));
    }
  });

  test('an address that is none is refused for that', () async {
    await expectLater(
      call(() => direct.save(server.copyWith(name: ' '))),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
            .having((e) => e.args['reason'], 'reason', isNull),
      ),
    );
  });
}
