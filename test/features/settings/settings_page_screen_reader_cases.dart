part of 'settings_page_view_test.dart';

/// What a screen reader meets on a page of Settings.
void _screenReaderCases() {
  testWidgets('each row of a page is a stop of its own for a screen reader, and '
      'each control says what it is for', (tester) async {
    final semantics = tester.ensureSemantics();
    tester.view
      ..physicalSize = const Size(800, 1400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pumpPage(
      tester,
      NativeSheetDetailConfig(
        id: 'profile',
        title: 'Profile',
        sections: const [
          NativeSheetSectionConfig(
            title: 'Account',
            footer: 'Seen by others.',
            items: [
              NativeSheetItemConfig(
                id: 'name',
                title: 'Name',
                subtitle: 'Your first name.',
                kind: NativeSheetItemKind.textField,
                value: 'Wren',
              ),
              NativeSheetItemConfig(
                id: 'bio',
                title: 'Bio',
                kind: NativeSheetItemKind.textField,
                value: '',
              ),
              NativeSheetItemConfig(
                id: 'key',
                title: 'Key',
                kind: NativeSheetItemKind.secureTextField,
                value: 'abc',
              ),
              NativeSheetItemConfig(
                id: 'speed',
                title: 'Speed',
                subtitle: 'How fast it reads.',
                kind: NativeSheetItemKind.slider,
                value: 2,
                min: 0,
                max: 5,
              ),
              NativeSheetItemConfig(id: 'password', title: 'Password'),
            ],
          ),
        ],
      ),
    );
    check([
      for (final stop in screenReaderStops(tester))
        [
          '${stop.label}${stop.value.isEmpty ? '' : ': ${stop.value}'}',
          if (stop.flagsCollection.isSlider) stop.hint,
        ].join('. '),
    ]).deepEquals([
      'Profile',
      'Account',
      'Name: Wren',
      'Your first name.',
      'Bio',
      'Key: \u2022\u2022\u2022',
      'Show Password',
      'Speed: 2.00. How fast it reads.',
      'Password',
      'Seen by others.',
    ]);
    semantics.dispose();
  });

  testWidgets('a screen reader meets no row without words: one with a menu is the '
      'row and its menu, one that can\'t be used says so', (tester) async {
    final semantics = tester.ensureSemantics();
    final page = ValueNotifier(
      NativeSheetDetailConfig(
        id: 'accounts',
        title: 'Accounts',
        items: const [
          NativeSheetItemConfig(
            id: 'harbour',
            title: 'Harbour',
            subtitle: 'In use',
            rowActions: [NativeSheetRowAction(id: 'leave', label: 'Sign Out')],
          ),
          NativeSheetItemConfig(id: 'quay', title: 'Quay', disabled: true),
          NativeSheetItemConfig(
            id: 'sound',
            title: 'Sound',
            kind: NativeSheetItemKind.toggle,
            value: true,
            disabled: true,
          ),
          NativeSheetItemConfig(
            id: 'address',
            title: 'Address',
            kind: NativeSheetItemKind.textField,
            value: 'https://quay.example',
            disabled: true,
          ),
          NativeSheetItemConfig(
            id: 'about',
            title: 'About',
            kind: NativeSheetItemKind.readOnlyText,
            value: 'By the water.',
            disabled: true,
          ),
          NativeSheetItemConfig(
            id: 'source',
            title: 'Source',
            kind: NativeSheetItemKind.code,
            value: 'quay = 1',
            disabled: true,
          ),
        ],
      ),
    );
    addTearDown(page.dispose);
    await _pumpPage(tester, page.value, follows: page);
    List<String> stops() => [
      for (final stop in androidStops(tester))
        [
          stop.label.isEmpty ? '(${stop.tooltip})' : stop.label,
          if (stop.flagsCollection.isEnabled == Tristate.isFalse) 'off',
        ].join(' '),
    ];
    const rows = [
      'Accounts',
      'Harbour. In use',
      '(More)',
      'Quay off',
      'Sound off',
      'Address off',
      'About\nBy the water. off',
      // Still read, scrolled and copied from.
      'Source',
    ];
    check(stops()).deepEquals(rows);

    // While Done works nothing takes a press, and nothing else is different.
    page.value = NativeSheetDetailConfig(
      id: 'accounts',
      title: 'Accounts',
      items: page.value.items,
      busy: true,
    );
    await tester.pump(const Duration(milliseconds: 100));
    check(stops().where((stop) => stop.startsWith('()'))).isEmpty();
    check(stops()).contains('Source off');
    semantics.dispose();
  });

  testWidgets('with Reduce Motion on, the animation speed is one stop that says it '
      "is unavailable, and a keyboard can't change it", (tester) async {
    final semantics = tester.ensureSemantics();
    final container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(
          const AppSettings(reduceMotion: true, animationSpeed: 1.5),
        ),
      ],
    );
    addTearDown(container.dispose);
    final page = container.read(
      core.settingsPageProvider(
        core.SettingsPageRequest(
          pageId: core.settingsAccessibilityPageId,
          client: settingsClientFor(defaultTargetPlatform),
        ),
      ),
    )!;
    final controller = await _pumpPage(tester, nativeSheetDetailOf(page));
    final speed = androidStops(tester)
        .where((stop) => stop.label.isEmpty || stop.flagsCollection.isSlider)
        .single;
    check(speed.label).equals('Animation Speed');
    check(speed.value).equals('1.50');
    check(speed.flagsCollection.isEnabled).equals(Tristate.isFalse);
    check(speed.hasAction(SemanticsAction.increase)).isFalse();
    check(speed.hasAction(SemanticsAction.decrease)).isFalse();

    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
    }
    check(
      controller.changes.where((change) => change.$1 == 'animation-speed'),
    ).isEmpty();
    semantics.dispose();
  }, variant: const TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.iOS,
  }));

  testWidgets('looks that can\'t be chosen say so and take no press', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _pumpPage(
      tester,
      NativeSheetDetailConfig(
        id: 'looks',
        title: 'Looks',
        items: const [
          NativeSheetItemConfig(
            id: 'look',
            title: 'Look',
            kind: NativeSheetItemKind.appearanceTiles,
            value: 'dark',
            disabled: true,
            options: [
              NativeSheetOptionConfig(id: 'light', label: 'Light'),
              NativeSheetOptionConfig(id: 'dark', label: 'Dark'),
            ],
          ),
        ],
      ),
    );
    final tiles = androidStops(tester).skip(1).toList();
    check([for (final tile in tiles) tile.label]).deepEquals(['Light', 'Dark']);
    for (final tile in tiles) {
      check(tile.flagsCollection.isEnabled).equals(Tristate.isFalse);
      check(tile.hasAction(SemanticsAction.tap)).isFalse();
    }
    semantics.dispose();
  });

  testWidgets("iOS 26's own slider is named, with its value as written, and "
      'nothing beside it says that again', (tester) async {
    stubNativePlatformViews();
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    final semantics = tester.ensureSemantics();
    await _pumpPage(
      tester,
      NativeSheetDetailConfig(
        id: 'voice',
        title: 'Voice',
        items: const [
          NativeSheetItemConfig(
            id: 'speed',
            title: 'Speed',
            subtitle: 'How fast it reads.',
            kind: NativeSheetItemKind.slider,
            value: 2,
            min: 0,
            max: 5,
          ),
        ],
      ),
    );
    check(
      tester.widget<CNSlider>(find.byType(CNSlider)).semanticLabel,
    ).equals('Speed, 2.00');
    // The slider has no place for it, so it stays.
    check(find.bySemanticsLabel('How fast it reads.').evaluate()).length.equals(1);
    check(find.bySemanticsLabel(RegExp('^Speed\\s*(2.00)?\$')).evaluate()).isEmpty();
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
