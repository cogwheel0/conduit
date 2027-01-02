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
    check(stops().where((stop) => stop == '()')).isEmpty();
    semantics.dispose();
  });
}
