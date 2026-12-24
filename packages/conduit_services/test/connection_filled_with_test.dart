@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// A connection saved from a window that was filled before another window
/// changed it: what this one did not change stays as the other left it.
void main() {
  late CoreRuntime runtime;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('filled-with-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
  });

  final changedElsewhere = throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
        .having((e) => e.args['reason'], 'reason', 'moved'),
  );

  group('Direct', () {
    late DirectService direct;
    late DirectConnectionSummary filled;

    setUp(() async {
      direct = DirectService(runtime.container);
      filled = (await direct.save(
        const DirectConnectionEdit(
          name: 'Gateway',
          kind: DirectKind.openai,
          baseUrl: 'https://llm.example.com/v1',
          apiKey: 'old-key',
          customHeaders: <String, String>{'X-Gone': 'a', 'X-Kept': 'b'},
        ),
      )).connections.single;
      addTearDown(() => direct.remove(filled.id));
    });

    /// What the Mac's form sends when nothing in it was touched.
    DirectConnectionEdit untouched(DirectConnectionSummary was) =>
        DirectConnectionEdit(
          id: was.id,
          name: was.name,
          kind: was.kind,
          baseUrl: was.baseUrl,
          apiMode: was.apiMode,
          apiVersion: was.apiVersion,
          apiKeyHeader: was.apiKeyHeader,
          modelIdPrefix: was.modelIdPrefix,
          enabled: was.enabled,
          manualModelIds: was.manualModelIds,
          allowSelfSignedCertificates: was.allowSelfSignedCertificates,
          tailscaleRouting: was.tailscaleRouting,
          tags: was.tags,
          filledWith: was,
        );
    Future<DirectConnectionProfile> stored() async =>
        (await runtime.container.read(directConnectionProfilesProvider.future))
            .single;

    test('keeps every field and secret set elsewhere', () async {
      await direct.save(
        untouched(filled).copyWith(
          name: 'Theirs',
          // How a window may write it, which is no other address.
          baseUrl: 'https://llm.example.com/v1/',
          apiMode: DirectApiMode.responses,
          apiVersion: '2024-10-21',
          apiKeyHeader: true,
          enabled: false,
          manualModelIds: ['model-t'],
          allowSelfSignedCertificates: true,
          tailscaleRouting: 'always',
          tags: ['theirs'],
          apiKey: 'their-key',
          customHeaders: {'X-Gone': '', 'X-Theirs': 'c'},
        ),
      );
      await direct.save(
        untouched(filled).copyWith(
          modelIdPrefix: 'mine',
          customHeaders: {'X-Mine': 'd'},
        ),
      );
      final now = await stored();
      expect(now.modelIdPrefix, 'mine');
      expect(now.name, 'Theirs');
      expect(now.baseUrl, 'https://llm.example.com/v1');
      expect(now.openAiApiMode, DirectOpenAiApiMode.responses);
      expect(now.apiVersion, '2024-10-21');
      expect(now.apiKeyAuthMode, DirectApiKeyAuthMode.apiKeyHeader);
      expect(now.enabled, isFalse);
      expect(now.manualModelIds, ['model-t']);
      expect(now.allowSelfSignedCertificates, isTrue);
      expect(now.tailscaleRouting.storageValue, 'always');
      expect(now.tags, ['theirs']);
      expect(now.apiKey, 'their-key');
      expect(now.customHeaders, {
        'X-Kept': 'b',
        'X-Theirs': 'c',
        'X-Mine': 'd',
      });

      // Clear takes away the headers the window showed, no others.
      await direct.save(untouched(filled).copyWith(customHeaders: const {}));
      expect((await stored()).customHeaders, {'X-Theirs': 'c', 'X-Mine': 'd'});
    });

    test('moved here, takes nothing that was set elsewhere along', () async {
      await direct.save(
        untouched(filled).copyWith(
          allowSelfSignedCertificates: true,
          tailscaleRouting: 'always',
          customHeaders: {'X-Theirs': 'c'},
        ),
      );
      await direct.save(
        untouched(filled)
            .copyWith(baseUrl: 'https://mine.example.org/v1', apiKey: 'mine'),
      );
      final now = await stored();
      expect(now.baseUrl, 'https://mine.example.org/v1');
      expect(now.apiKey, 'mine');
      expect(now.allowSelfSignedCertificates, isFalse);
      expect(now.tailscaleRouting.storageValue, filled.tailscaleRouting);
      expect(now.customHeaders, isEmpty);
    });

    test('clearing the headers clears those the window showed, in any case, '
        'and none it never saw', () async {
      // Theirs: X-Kept respelled, X-Gone taken away, one added.
      await direct.save(
        untouched(filled).copyWith(
          customHeaders: {'X-Gone': '', 'x-kept': 'b2', 'X-Theirs': 'c'},
        ),
      );
      await direct.save(untouched(filled).copyWith(customHeaders: const {}));
      expect((await stored()).customHeaders, {'X-Theirs': 'c'});

      // A window that was shown none has none to clear.
      final none = filled.copyWith(customHeaderNames: const []);
      await direct.save(untouched(none).copyWith(customHeaders: const {}));
      expect((await stored()).customHeaders, {'X-Theirs': 'c'});
    });

    test('a key removed elsewhere does not come back', () async {
      await direct.save(untouched(filled).copyWith(apiKey: ''));
      await direct.save(untouched(filled).copyWith(name: 'Mine'));
      expect((await stored()).name, 'Mine');
      expect((await stored()).apiKey, isNull);
    });

    for (final there in [
      'https://elsewhere.example.net/v1',
      // Another path of the same server is another address too.
      'https://llm.example.com/v2',
    ]) {
      test('is refused once it was moved to $there, and the new key stays',
          () async {
        await direct.save(
          untouched(filled).copyWith(baseUrl: there, apiKey: 'their-key'),
        );
        final old = untouched(filled).copyWith(name: 'Mine', apiKey: 'typed');
        await expectLater(direct.save(old), changedElsewhere);
        await expectLater(direct.test(old), changedElsewhere);
        // Moved here too, to a third server.
        final moved = old.copyWith(baseUrl: 'https://mine.example.org/v1');
        await expectLater(direct.save(moved), changedElsewhere);
        final now = await stored();
        expect(now.baseUrl, there);
        expect(now.apiKey, 'their-key');
      });
    }

    test('is refused once its id is gone, as changed elsewhere to the window '
        'that showed it', () async {
      final gone = untouched(filled).copyWith(id: 'gone', apiKey: 'typed');
      await expectLater(direct.save(gone), changedElsewhere);
      await expectLater(direct.test(gone), changedElsewhere);
      await expectLater(
        direct.save(gone.copyWith(filledWith: null)),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.notFound,
          ),
        ),
      );
    });
  });

  group('Hermes', () {
    late HermesAdminService admin;
    late HermesConnectionDto filled;

    setUp(() async {
      final events = EventBus();
      admin = HermesAdminService(
        runtime.container,
        events: events,
        hermes: HermesService(runtime.container, events: events),
      );
      filled = (await admin.saveConnection(
        const HermesConnectionEdit(
          name: 'Agent',
          baseUrl: 'https://agent.example.com',
          apiKey: 'old-key',
          accessHeaders: [
            HermesAccessHeaderEdit(name: 'X-Gone', value: 'a'),
            HermesAccessHeaderEdit(name: 'X-Kept', value: 'b'),
          ],
        ),
      )).connections.single;
      addTearDown(() async {
        await admin.deleteConnection(filled.id);
        await admin.setEnabled(false);
        admin.dispose();
      });
    });

    /// What the Mac's form sends when nothing in it was touched.
    HermesConnectionEdit untouched(HermesConnectionDto was) =>
        HermesConnectionEdit(
          id: was.id,
          baseUrl: was.baseUrl,
          mode: was.mode,
          desktopAuthKind: was.desktopAuthKind,
          desktopProfile: was.desktopProfile,
          allowSelfSignedCertificates: was.allowSelfSignedCertificates,
          tailscaleRouting: was.tailscaleRouting,
          filledWith: was,
        );
    Future<HermesConfig> stored() => runtime.container
        .read(hermesConfigProvider.notifier)
        .savedConnectionConfig(filled.id);

    test('keeps every field and secret set elsewhere', () async {
      await admin.saveConnection(
        untouched(filled).copyWith(
          name: 'Theirs',
          desktopAuthKind: 'nativePkce',
          desktopProfile: 'theirs',
          allowSelfSignedCertificates: true,
          tailscaleRouting: 'always',
          apiKey: 'their-key',
          memoryKey: 'their-memory',
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-Kept'),
            HermesAccessHeaderEdit(name: 'X-Theirs', value: 'c'),
          ],
        ),
      );
      await admin.saveConnection(
        untouched(filled).copyWith(
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-Gone'),
            HermesAccessHeaderEdit(name: 'X-Renamed', savedName: 'X-Kept'),
            HermesAccessHeaderEdit(name: 'X-Mine', value: 'd'),
          ],
        ),
      );
      final now = await stored();
      expect(now.name, 'Theirs');
      expect(now.desktopAuthKind, HermesDesktopAuthKind.nativePkce);
      expect(now.desktopProfile, 'theirs');
      expect(now.allowSelfSignedCertificates, isTrue);
      expect(now.tailscaleRouting.storageValue, 'always');
      expect(now.apiKey, 'their-key');
      expect(now.sessionKey, 'their-memory');
      expect(now.accessHeaders, {
        'X-Renamed': 'b',
        'X-Mine': 'd',
        'X-Theirs': 'c',
      });
    });

    test('moved here, takes nothing that was set elsewhere along', () async {
      await admin.saveConnection(
        untouched(filled).copyWith(
          allowSelfSignedCertificates: true,
          tailscaleRouting: 'always',
        ),
      );
      await admin.saveConnection(
        untouched(filled)
            .copyWith(baseUrl: 'https://mine.example.org', apiKey: 'mine'),
      );
      final now = await stored();
      expect(now.baseUrl, 'https://mine.example.org');
      expect(now.apiKey, 'mine');
      expect(now.allowSelfSignedCertificates, isFalse);
      expect(now.tailscaleRouting.storageValue, filled.tailscaleRouting);
    });

    /// Another window takes X-Gone away and respells X-Kept.
    Future<void> headersElsewhere() => admin.saveConnection(
      untouched(filled).copyWith(
        accessHeaders: const [
          HermesAccessHeaderEdit(name: 'x-kept', savedName: 'X-Kept'),
        ],
      ),
    );

    test('headers are told apart in any case, and keep the spelling saved '
        'last', () async {
      await headersElsewhere();
      await admin.saveConnection(
        untouched(filled).copyWith(
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-Gone'),
            HermesAccessHeaderEdit(name: 'X-Kept'),
            HermesAccessHeaderEdit(name: 'X-Mine', value: 'd'),
          ],
        ),
      );
      expect((await stored()).accessHeaders, {'x-kept': 'b', 'X-Mine': 'd'});

      // Respelled here, then taken away here.
      await admin.saveConnection(
        untouched(filled).copyWith(
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-KEPT', savedName: 'X-Kept'),
          ],
        ),
      );
      expect((await stored()).accessHeaders, {'X-KEPT': 'b', 'X-Mine': 'd'});
      await admin.saveConnection(
        untouched(filled).copyWith(accessHeaders: const []),
      );
      expect((await stored()).accessHeaders, {'X-Mine': 'd'});
    });

    test('a header renamed here after it was removed elsewhere asks for its '
        'value, and is not left out', () async {
      await headersElsewhere();
      await expectLater(
        admin.saveConnection(
          untouched(filled).copyWith(
            accessHeaders: const [
              HermesAccessHeaderEdit(name: 'X-New', savedName: 'X-Gone'),
              HermesAccessHeaderEdit(name: 'X-Kept'),
            ],
          ),
        ),
        throwsA(
          isA<RpcError>().having((e) => e.args, 'args', {
            'reason': 'accessHeader',
            'issue': 'invalidValue',
            'header': 'X-New',
          }),
        ),
      );
      expect((await stored()).accessHeaders, {'x-kept': 'b'});
    });

    test('moved here, sends no kept header along, nor its value changed '
        'elsewhere', () async {
      await admin.saveConnection(
        untouched(filled).copyWith(
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-Gone'),
            HermesAccessHeaderEdit(name: 'X-Kept', value: 'theirs'),
          ],
        ),
      );
      await admin.saveConnection(
        untouched(filled).copyWith(
          baseUrl: 'https://mine.example.org',
          apiKey: 'mine',
          accessHeaders: const [
            HermesAccessHeaderEdit(name: 'X-Mine-Too', savedName: 'X-Gone'),
            HermesAccessHeaderEdit(name: 'X-Kept'),
            HermesAccessHeaderEdit(name: 'X-Mine', value: 'd'),
          ],
        ),
      );
      expect((await stored()).baseUrl, 'https://mine.example.org');
      expect((await stored()).accessHeaders, {'X-Mine': 'd'});
    });

    test('moves though a header it kept was removed elsewhere', () async {
      await headersElsewhere();
      final moved = untouched(filled).copyWith(
        baseUrl: 'https://mine.example.org',
        apiKey: 'mine',
        accessHeaders: const [
          HermesAccessHeaderEdit(name: 'X-Gone'),
          HermesAccessHeaderEdit(name: 'X-Mine', value: 'd'),
        ],
      );
      await admin.saveConnection(moved);
      expect((await stored()).baseUrl, 'https://mine.example.org');
      expect((await stored()).accessHeaders, {'X-Mine': 'd'});
    });

    test('stays the kind of server another window made it', () async {
      await admin.saveConnection(
        untouched(filled).copyWith(mode: 'desktop', legacyToken: 'token'),
      );
      await admin.saveConnection(untouched(filled).copyWith(name: 'Mine'));
      final now = await stored();
      expect(now.name, 'Mine');
      expect(now.mode, HermesBackendMode.desktopGateway);
      expect(now.desktopCredentials?.legacyToken, 'token');
    });

    for (final there in [
      'https://elsewhere.example.net',
      'https://agent.example.com/hermes',
    ]) {
      test('is refused once it was moved to $there, and the new key stays',
          () async {
        await admin.saveConnection(
          untouched(filled).copyWith(baseUrl: there, apiKey: 'their-key'),
        );
        final old = untouched(filled).copyWith(name: 'Mine', apiKey: 'typed');
        await expectLater(admin.saveConnection(old), changedElsewhere);
        await expectLater(admin.testConnection(old), changedElsewhere);
        await expectLater(admin.profiles(old), changedElsewhere);
        // Moved here too, to a third server.
        final moved = old.copyWith(baseUrl: 'https://mine.example.org');
        await expectLater(admin.saveConnection(moved), changedElsewhere);
        final now = await stored();
        expect(now.baseUrl, there);
        expect(now.apiKey, 'their-key');
      });
    }

    test('two saves at once are both kept', () async {
      await Future.wait([
        admin.saveConnection(
          untouched(filled).copyWith(tailscaleRouting: 'always'),
        ),
        admin.saveConnection(
          untouched(filled).copyWith(allowSelfSignedCertificates: true),
        ),
      ]);
      final now = await stored();
      expect(now.tailscaleRouting.storageValue, 'always');
      expect(now.allowSelfSignedCertificates, isTrue);
    });

    test('is refused behind a save that moves it', () async {
      final moves = admin.saveConnection(
        untouched(
          filled,
        ).copyWith(baseUrl: 'https://elsewhere.example.net', apiKey: 'theirs'),
      );
      await expectLater(
        admin.saveConnection(untouched(filled).copyWith(apiKey: 'typed')),
        changedElsewhere,
      );
      await moves;
      final now = await stored();
      expect(now.baseUrl, 'https://elsewhere.example.net');
      expect(now.apiKey, 'theirs');
    });

    test('an address changed here is saved as typed', () async {
      await admin.saveConnection(
        untouched(filled).copyWith(baseUrl: 'https://agent.example.com/lab/'),
      );
      expect((await stored()).baseUrl, 'https://agent.example.com/lab/');
    });
  });
}
