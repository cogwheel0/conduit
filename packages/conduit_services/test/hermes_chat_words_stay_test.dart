@TestOn('vm')
library;

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

const _session = 'stored-1';
const _chat = 'local:hermes_$_session';

/// Three saved Desktop Gateways, the first in use.
final class _Saved extends HermesConfigController {
  _Saved(this.connections);

  @override
  final List<HermesConnectionProfile> connections;

  HermesConfig _configOf(HermesConnectionProfile profile) => HermesConfig(
    enabled: true,
    connectionId: profile.id,
    baseUrl: profile.baseUrl,
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  );

  @override
  HermesConfig build() => _configOf(connections.first);

  void use(HermesConnectionProfile profile) => state = _configOf(profile);
}

/// What is typed or named in a Hermes chat still open after the user switched
/// to another connection: nothing of it goes there.
void main() {
  late FakeHermesGateway harbour;
  late FakeHermesGateway orchard;
  late FakeHermesGateway pier;
  late _Saved saved;
  late ProviderContainer container;
  late HermesCardsService cards;
  late HermesService hermes;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    harbour = await FakeHermesGateway.start();
    addTearDown(harbour.close);
    orchard = await FakeHermesGateway.start();
    addTearDown(orchard.close);
    pier = await FakeHermesGateway.start();
    addTearDown(pier.close);
    for (final gateway in [harbour, orchard, pier]) {
      gateway.answers['complete.slash'] = (_) => {
        'items': [
          {'text': '/review', 'display': '/review', 'meta': ''},
        ],
        'replace_from': 0,
      };
      gateway.answers['complete.path'] = (_) => {
        'items': [
          {'text': '@file:tides.md', 'display': 'tides.md', 'meta': 'file'},
        ],
      };
    }
    saved = _Saved([
      HermesConnectionProfile(
        id: 'harbour',
        name: 'Harbour',
        baseUrl: harbour.baseUrl,
        documentTrustPrincipalId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      ),
      HermesConnectionProfile(
        id: 'orchard',
        name: 'Orchard',
        baseUrl: orchard.baseUrl,
        documentTrustPrincipalId: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
      ),
      HermesConnectionProfile(
        id: 'pier',
        name: 'Pier',
        baseUrl: pier.baseUrl,
        documentTrustPrincipalId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
      ),
    ]);
    container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(() => saved),
        hermesApiServiceProvider.overrideWith((ref) {
          final service = HermesDesktopApiService(
            config: ref.watch(hermesConfigProvider),
          );
          ref.onDispose(service.close);
          return service;
        }),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    hermes = HermesService(container, events: events);
    cards = HermesCardsService(
      container,
      events,
      hold: (_) async => container,
      release: (_) {},
      connection: hermes.connection,
    );
    // A turn of the chat ran on Harbour.
    hermes
      ..setRunning(_session, true)
      ..setRunning(_session, false);
    saved.use(saved.connections[1]);
    container.read(hermesApiServiceProvider);
  });

  /// The user switches once more, from Orchard to Pier.
  void switchAgain() {
    saved.use(saved.connections[2]);
    container.read(hermesApiServiceProvider);
  }

  test('its `/` commands and `@` paths are completed nowhere', () async {
    for (final complete in [cards.completeSlash, cards.completePath]) {
      final offered = await complete(
        const HermesCompleteRequest(chatId: _chat, text: '/review the tides'),
      );
      expect(offered.items, isEmpty);
    }
    expect(orchard.calls, isEmpty);
    expect(harbour.calls, isEmpty);
  });

  final typed = <String, Future<Object?> Function()>{
    'a side question': () => cards.ask(
      const HermesSideTaskStart(chatId: _chat, kind: 'btw', text: 'And at six'),
    ),
    'what to keep of a compacted chat': () =>
        cards.compact(const HermesCompact(chatId: _chat, focus: 'the tides')),
    'new words for a queued message': () => cards.editQueued(
      const HermesQueuedTurnEdit(chatId: _chat, turnId: 't', text: 'At seven'),
    ),
  };
  for (final (again, MapEntry(key: name, value: action)) in [
    for (final again in [false, true])
      for (final action in typed.entries) (again, action),
  ]) {
    test(
      '$name is refused there${again ? ', also after one more switch' : ''}',
      () async {
        if (again) switchAgain();
        await expectLater(
          action(),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
        expect([...orchard.calls, ...pier.calls], isEmpty);
      },
    );
  }

  test('of two connections with a chat of the same id, a window shows the one '
      'used last', () async {
    String? owner() =>
        hermes.connection.transcripts.elsewhere(_session)?.connection;
    String? identityOf(int index) =>
        HermesConfigController.connectionIdentityFor(saved.connections[index]);
    expect(owner(), identityOf(0));
    hermes
      ..setRunning(_session, true)
      ..setRunning(_session, false);
    switchAgain();
    expect(owner(), identityOf(1));
  });

  test('a chat of the connection in use, and a new one, are completed as '
      'before', () async {
    hermes.setRunning('stored-2', true);
    for (final chatId in ['local:hermes_stored-2', null]) {
      final offered = await cards.completeSlash(
        HermesCompleteRequest(chatId: chatId, text: '/rev'),
      );
      expect(offered.items, hasLength(1));
    }
    expect(orchard.paramsOf('complete.slash'), hasLength(2));
  });
}
