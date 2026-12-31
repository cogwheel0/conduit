part of 'settings_account_pages_test.dart';

/// Hermes connections 'Harbour', 'Orchard' and 'Quay', the first in use.
final class _Hermes extends HermesConfigController {
  /// The switch asked for waits for this.
  var mayEnd = Completer<void>();
  final switchedTo = <String>[];

  /// The one whose switch fails.
  String? refused;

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
  Future<HermesConfig> savedConnectionConfig(String connectionId) async =>
      state.copyWith(connectionId: connectionId);

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async {
    await mayEnd.future;
    if (connectionId == refused) throw StateError('no');
    if (!(wanted?.call() ?? true)) return;
    switchedTo.add(connectionId);
    state = state.copyWith(connectionId: connectionId);
  }
}

void _hermesAccountCases() {
  group('Accounts left open, with two Hermes connections,', () {
    late _Rig rig;
    late _Hermes hermes;

    Future<void> open(
      WidgetTester tester, {
      String page = nativeAccountsDetailId,
    }) async {
      rig = await _pump(
        tester,
        home: SettingsDetailPage(detailId: page),
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          openWebUiAccountsProvider.overrideWith((ref) async => const []),
          hermesConfigProvider.overrideWith(_Hermes.new),
        ],
      );
      hermes = rig.container.read(hermesConfigProvider.notifier) as _Hermes;
      if (page != nativeAccountsDetailId) return;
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

    testWidgets('ticks one picked in Settings › Hermes with the press, which '
        'overtakes no later one', (tester) async {
      await open(tester);
      await press(tester, 'Orchard');
      await rig.change(hermesSettingsRowId('use', 'Quay'), true);
      check(because: 'waits', rig.ticked()).deepEquals(['Quay']);
      await press(tester, 'Harbour');
      check(rig.ticked()).deepEquals(['Harbour']);
      hermes.mayEnd.complete();
      await tester.pumpAndSettle();
      check(rig.ticked()).deepEquals(['Harbour']);
      check(rig.container.read(hermesActiveConnectionIdProvider))
          .equals('Harbour');
    });

    for (final (where, page, use) in [
      (
        'Settings › Hermes',
        hermesSettingsPageId,
        hermesSettingsRowId('use', 'Orchard'),
      ),
      (
        'its own page',
        hermesConnectionPageId('Orchard'),
        hermesConnectionRowId('use', 'Orchard'),
      ),
    ]) {
      testWidgets('a switch that fails is told on $where, but not once another '
          'was picked', (tester) async {
        await open(tester, page: page);
        final failed = find.text(_l10n.hermesSwitchConnectionFailed);
        for (final overtaken in [true, false]) {
          hermes
            ..mayEnd = Completer()
            ..refused = 'Orchard';
          rig.container
              .read(settingsControllerProvider)
              .handle(NativeSheetControlChanged(id: use, value: true));
          // Its page is busy until the switch has ended.
          await tester.pump(const Duration(milliseconds: 100));
          final read = rig.container.read;
          check(read(hermesConnectionPressedProvider)).equals('Orchard');
          Future<void>? later;
          if (overtaken) {
            later = read(hermesConnectionPressedProvider.notifier).during(
              'Quay',
              (press) => activatePressedHermesConnection(read, press),
            );
          }
          hermes.mayEnd.complete();
          await tester.pumpAndSettle();
          await later;
          check(
            because: 'overtaken $overtaken',
            failed.evaluate().length,
          ).equals(overtaken ? 0 : 1);
        }
      });
    }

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
