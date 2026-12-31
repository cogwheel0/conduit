part of 'settings_account_pages_test.dart';

/// Hermes connections 'Harbour', 'Orchard' and 'Quay', the first in use.
final class _Hermes extends HermesConfigController {
  /// The switch asked for waits for this.
  final mayEnd = Completer<void>();
  final switchedTo = <String>[];

  @override
  List<HermesConnectionProfile> get connections => [
    for (final name in ['Harbour', 'Orchard', 'Quay'])
      HermesConnectionProfile(
        id: name,
        name: name,
        baseUrl: 'https://hermes.example.com',
        documentTrustPrincipalId: name,
      ),
  ];

  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.com',
    apiKey: 'synthetic',
    connectionId: 'Harbour',
  );

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async {
    await mayEnd.future;
    if (!(wanted?.call() ?? true)) return;
    switchedTo.add(connectionId);
    state = state.copyWith(connectionId: connectionId);
  }
}

void _hermesAccountCases() {
  group('Accounts left open, with two Hermes connections,', () {
    late _Rig rig;
    late _Hermes hermes;

    Future<void> open(WidgetTester tester) async {
      rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: nativeAccountsDetailId),
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          openWebUiAccountsProvider.overrideWith((ref) async => const []),
          hermesConfigProvider.overrideWith(_Hermes.new),
        ],
      );
      hermes = rig.container.read(hermesConfigProvider.notifier) as _Hermes;
      check(rig.ticked()).deepEquals(['Harbour']);
    }

    Future<void> press(WidgetTester tester, String name) async {
      final row = find.text(name);
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    testWidgets('ticks one switched to elsewhere', (tester) async {
      await open(tester);
      hermes.setActiveConnection('Orchard').ignore();
      hermes.mayEnd.complete();
      await tester.pumpAndSettle();
      check(rig.ticked()).deepEquals(['Orchard']);
    });

    testWidgets('ticks the pressed one before the switch ends, and after', (
      tester,
    ) async {
      await open(tester);
      await press(tester, 'Orchard');
      check(rig.container.read(hermesActiveConnectionIdProvider))
          .equals('Harbour');
      check(because: 'on its way', rig.ticked()).deepEquals(['Orchard']);
      // As the card atop Settings names it.
      final card = readNativeAccountCard(
        rig.container.read,
        _l10n,
        account: null,
      );
      check(card.title).equals('Orchard');
      hermes.mayEnd.complete();
      await tester.pumpAndSettle();
      check(because: 'done', rig.ticked()).deepEquals(['Orchard']);
    });

    testWidgets('goes by the last of two pressed before the first is through', (
      tester,
    ) async {
      await open(tester);
      await press(tester, 'Orchard');
      await press(tester, 'Harbour');
      check(because: 'on its way', rig.ticked()).deepEquals(['Harbour']);
      hermes.mayEnd.complete();
      await tester.pumpAndSettle();
      check(because: 'done', rig.ticked()).deepEquals(['Harbour']);
      check(rig.container.read(hermesActiveConnectionIdProvider))
          .equals('Harbour');
    });

    testWidgets('one that waits its turn is not sent once another was pressed '
        'elsewhere', (tester) async {
      await open(tester);
      final context = tester.element(find.text('Quay'));
      await press(tester, 'Orchard');
      await press(tester, 'Quay');
      check(because: 'waits', rig.ticked()).deepEquals(['Quay']);
      // As the header's picker does.
      final read = rig.container.read;
      final picked = read(hermesConnectionPressedProvider.notifier).during(
        'Harbour',
        (press) => switchHermesConnectionFor(context, read, press),
      );
      await tester.pumpAndSettle();
      check(rig.ticked()).deepEquals(['Harbour']);
      hermes.mayEnd.complete();
      check(await picked).isTrue();
      await tester.pumpAndSettle();
      check(rig.ticked()).deepEquals(['Harbour']);
      check(hermes.switchedTo).deepEquals(['Harbour']);
      check(read(hermesActiveConnectionIdProvider)).equals('Harbour');
    });

    testWidgets('ticks the one still in use again once a switch fails', (
      tester,
    ) async {
      await open(tester);
      await press(tester, 'Orchard');
      check(because: 'on its way', rig.ticked()).deepEquals(['Orchard']);
      hermes.mayEnd.completeError(StateError('no'));
      await tester.pumpAndSettle();
      check(because: 'failed', rig.ticked()).deepEquals(['Harbour']);
    });
  });
}
