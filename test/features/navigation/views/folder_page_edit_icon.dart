part of 'folder_page_test.dart';

/// One whose server is asked for as the account changes.
final class _NamedFolderApi extends _FakeFolderApiService {
  @override
  ServerConfig get serverConfig => const ServerConfig(
    id: 'server-a',
    name: 'Server A',
    url: 'https://server-a.example.test',
  );
}

/// One whose server knows a folder of the name asked for, not listed here yet.
final class _TakenThereApi extends _FakeFolderApiService {
  bool taken = true;

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    String? parentId,
  }) async {
    if (!taken) {
      return super.updateFolder(id, name: name, data: data, meta: meta);
    }
    final request = RequestOptions();
    throw DioException.badResponse(
      statusCode: 400,
      requestOptions: request,
      response: Response<Object?>(
        requestOptions: request,
        statusCode: 400,
        data: const {'detail': '[ERROR: Folder already exists]'},
      ),
    );
  }
}

/// One whose folder is long in coming.
final class _SlowFolderApi extends _FakeFolderApiService {
  Completer<void>? gate;
  String? icon;

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    Object? authSnapshot,
  }) async {
    await gate?.future;
    final folder = await super.getFolderById(id);
    return {
      ...?folder,
      if (icon case final icon?) 'meta': {'icon': icon},
    };
  }
}

typedef _Change = Future<void> Function(WidgetTester tester, Finder field);

void _editIconTests() {
  testWidgets('at a large text size Edit Folder shows its hint whole', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(400, 1600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _buildHarness(
        api: _FakeFolderApiService(),
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-overflow-button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final field = find.byKey(const ValueKey<String>('folder-edit-name-field'));
    await tester.enterText(field, '');
    await tester.pumpAndSettle();
    while (tester.takeException() != null) {
      // The page beneath, in the test font's wide letters.
    }
    final hints = find.descendant(of: field, matching: find.text('Folder Name'));
    final heights = [for (final it in hints.evaluate()) it.size!.height]..sort();
    // Two lines of the test font: it isn't cut at the end of the first.
    expect(heights.last, greaterThan(1.5 * 16 * 2));
    expect(heights.last, lessThanOrEqualTo(tester.getSize(field).height));
    await tester.enterText(field, 'Garden\nplans');
    expect(tester.widget<TextField>(field).controller!.text, 'Gardenplans');
  });

  for (final typed in [false, true]) {
    for (final (item, key, there) in [
      ('System Prompt', 'folder-system-prompt-field', 'Be helpful'),
      ('Edit Folder', 'folder-edit-name-field', 'Server Work'),
    ]) {
      testWidgets('$item ${typed ? 'keeps what is typed while' : 'follows'} '
          'the folder that is read', (tester) async {
        final api = _SlowFolderApi();
        await tester.pumpWidget(
          _buildHarness(
            api: api,
            folders: const [Folder(id: 'work', name: 'Work')],
          ),
        );
        await tester.pumpAndSettle();
        final gate = api.gate = Completer<void>();
        await tester.tap(
          find.byKey(const ValueKey<String>('folder-page-overflow-button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(item));
        Future<void> settled() async {
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await settled();
        final field = find.byKey(ValueKey<String>(key));
        if (typed) await tester.enterText(field, 'Tides');
        gate.complete();
        await settled();
        expect(
          tester.widget<TextField>(field).controller!.text,
          typed ? 'Tides' : there,
        );
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('the icon in Edit Folder ${typed ? 'stays as chosen while' : 'follows'} '
        'the folder that is read', (tester) async {
      final api = _SlowFolderApi();
      await tester.pumpWidget(
        _buildHarness(
          api: api,
          folders: const [Folder(id: 'work', name: 'Work')],
        ),
      );
      await tester.pumpAndSettle();
      final gate = api.gate = Completer<void>();
      api.icon = 'canoe';
      await tester.tap(
        find.byKey(const ValueKey<String>('folder-page-overflow-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit Folder'));
      Future<void> settled() async {
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await settled();
      final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
      String? icon() =>
          tester.widget<FolderEmojiField>(find.byType(FolderEmojiField)).icon;
      expect(icon(), isNot('canoe'));
      if (typed) {
        await tester.ensureVisible(emoji);
        await tester.enterText(emoji, '🔥');
      }
      gate.complete();
      await settled();
      expect(icon(), typed ? 'fire' : 'canoe');
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (item, what, key, change) in <(String, String, String, _Change)>[
    (
      'System Prompt',
      'its words',
      'folder-system-prompt-field',
      (tester, field) => tester.enterText(field, 'Tides'),
    ),
    (
      'Edit Folder',
      'the name',
      'folder-edit-name-field',
      (tester, field) => tester.enterText(field, 'Tides'),
    ),
    (
      'Edit Folder',
      'the icon',
      'folder-edit-name-field',
      (tester, _) async {
        final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
        await tester.ensureVisible(emoji);
        await tester.enterText(emoji, '🔥');
      },
    ),
  ]) {
    testWidgets('$item asks once $what changed, before that is thrown away, '
        'and only then', (tester) async {
      // Higher than the sheet, for a tap beside it.
      tester.view
        ..physicalSize = const Size(800, 1600)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _buildHarness(
          api: _FakeFolderApiService(),
          folders: const [Folder(id: 'work', name: 'Work')],
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byKey(ValueKey<String>(key));
      Future<void> open() async {
        await tester.tap(
          find.byKey(const ValueKey<String>('folder-page-overflow-button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(item));
        await tester.pumpAndSettle();
        expect(field, findsOneWidget);
      }

      await open();
      await tester.tap(find.byType(SheetCloseButton));
      await tester.pumpAndSettle();
      expect(field, findsNothing);

      await open();
      await change(tester, field);
      await tester.pumpAndSettle();
      for (final close in [
        find.byType(SheetCloseButton),
        find.text('Cancel'),
      ]) {
        await tester.ensureVisible(close);
        await tester.pumpAndSettle();
        await tester.tap(close);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keep Editing'));
        await tester.pumpAndSettle();
        expect(field, findsOneWidget);
      }
      await tester.ensureVisible(find.byType(SheetCloseButton));
      await tester.pumpAndSettle();
      await expectSheetAsks(tester, find.byType(SheetDismissGuard));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a folder edited without a look at its icon keeps it', (
    tester,
  ) async {
    final api = _FakeFolderApiService();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-overflow-button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey<String>('folder-edit-name-field')),
      'Renamed Work',
    );
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedName, 'Renamed Work');
    expect(api.lastUpdatedMeta, isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  final name = find.byKey(const ValueKey<String>('folder-edit-name-field'));
  final overflow = find.byKey(
    const ValueKey<String>('folder-page-overflow-button'),
  );
  String typed(WidgetTester tester) =>
      tester.widget<TextField>(name).controller!.text;

  testWidgets('a refused folder edit is told of on the page, and its form comes '
      'back as it was filled in', (tester) async {
    final api = _FakeFolderApiService()..away = true;
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'Renamed Work');
    final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
    await tester.ensureVisible(emoji);
    await tester.enterText(emoji, '🔥');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    expect(find.textContaining('Unable to connect to server'), findsOneWidget);

    api.away = false;
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Renamed Work');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedName, 'Renamed Work');
    expect(api.lastUpdatedMeta?['icon'], 'fire');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a folder name only the server knows is taken is told of by '
      'name, and its form comes back', (tester) async {
    final api = _TakenThereApi();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'Garden');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('The name “Garden” is already taken.'), findsOneWidget);

    api.taken = false;
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Garden');
    await tester.enterText(name, 'Orchard');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedName, 'Orchard');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a new icon alone sends no name, whatever the folder is called by '
      'then', (tester) async {
    // Read by the form as Server Work; the list has another device's name.
    final api = _FakeFolderApiService();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Field')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Server Work');
    final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
    await tester.ensureVisible(emoji);
    await tester.enterText(emoji, '🔥');
    api.away = true;
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    // Refused, the form has the icon chosen over the folder as it is now.
    api.away = false;
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Field');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedMeta?['icon'], 'fire');
    expect(api.lastUpdatedName, isNull);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a folder edit on its way covers no page, and refused after the '
      'page has gone it is told of all the same', (tester) async {
    final held = Completer<void>();
    final api = _NamedFolderApi()
      ..away = true
      ..held = held;
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'Renamed Work');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    var uncovered = false;
    final page = tester.state(find.byType(FolderPage)) as UncoveredPage;
    unawaited(page.untilUncovered().then((_) => uncovered = true));
    await tester.pump();
    expect(uncovered, isTrue);
    final container = ProviderScope.containerOf(page.context);

    NavigationService.router.go('/elsewhere');
    await tester.pumpAndSettle();
    expect(find.byType(FolderPage), findsNothing);
    held.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Unable to connect to server'), findsOneWidget);
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Renamed Work');

    // Sent again, and another account signs in before the answer: nothing for it.
    await tester.pump(const Duration(seconds: 10));
    final next = api.held = Completer<void>();
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    next.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Unable to connect to server'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a folder name that is taken keeps the form and what was typed', (
    tester,
  ) async {
    final api = _FakeFolderApiService();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'home', name: 'Home'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'home');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'home');
    expect(find.text('The name “home” is already taken.'), findsOneWidget);
    expect(api.lastUpdatedName, isNull);

    await tester.enterText(name, 'Homework');
    await tester.pumpAndSettle();
    expect(find.text('The name “home” is already taken.'), findsNothing);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    expect(api.lastUpdatedName, 'Homework');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets("on the iPhone a system prompt that is refused opens as it was "
      'filled in', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final present = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final shown = <String>[];
    final again = Completer<void>();
    messenger.setMockDecodedMessageHandler<Object?>(present, (message) async {
      final root =
          ((message! as List).single as PlatformNativeSheetResultRequest).root;
      shown.add(root.items.single.value! as String);
      expect(root.discardTitle, isNotNull);
      // What was refused is not saved yet.
      expect(root.edited ?? false, shown.length == 2);
      if (shown.length == 2) await again.future;
      return <Object?>[
        PlatformNativeSheetActionResult(
          actionId: 'save-folder-system-prompt',
          values: {'folder-system-prompt-value': 'Answer in metres'},
        ),
      ];
    });
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(present, null),
    );
    final bridge = NativeSheetBridge.instance..debugIsIOSOverride = true;
    addTearDown(() => bridge.debugIsIOSOverride = null);

    final api = _FakeFolderApiService()..away = true;
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('System Prompt'));
    await tester.pumpAndSettle();
    expect(shown, ['Be helpful']);
    expect(api.lastUpdatedData, isNull);
    expect(find.textContaining('Unable to connect to server'), findsOneWidget);

    api.away = false;
    await tester.tap(find.text('System Prompt'));
    await tester.pumpAndSettle();
    expect(shown, ['Be helpful', 'Answer in metres']);
    // What waits for the page to be free waits for this sheet too.
    var uncovered = false;
    final page = tester.state(find.byType(FolderPage)) as UncoveredPage;
    unawaited(page.untilUncovered().then((_) => uncovered = true));
    await tester.pump();
    expect(uncovered, isFalse);
    again.complete();
    await tester.pumpAndSettle();
    expect(uncovered, isTrue);
    expect(api.lastUpdatedData?['system_prompt'], 'Answer in metres');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'on the iPhone a taken name keeps the form as it was filled in and '
    'says so, and another name closes it',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      BasicMessageChannel<Object?> channel(String call) =>
          BasicMessageChannel<Object?>(
            'dev.flutter.pigeon.conduit.NativeSheetHostApi.$call',
            NativeSheetHostApi.pigeonChannelCodec,
          );
      final present = channel('presentResultSheet');
      final patch = channel('applyDetailPatch');
      final sheet = Completer<Object?>();
      PlatformNativeSheetDetail? opened;
      final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
      messenger
        ..setMockDecodedMessageHandler<Object?>(present, (message) {
          final request = (message! as List).single;
          opened = (request as PlatformNativeSheetResultRequest).root;
          return sheet.future;
        })
        ..setMockDecodedMessageHandler<Object?>(patch, (message) async {
          patches.add(
            (message! as List).single
                as PlatformNativeSheetApplyDetailPatchRequest,
          );
          return <Object?>[true];
        });
      addTearDown(
        () => messenger
          ..setMockDecodedMessageHandler<Object?>(present, null)
          ..setMockDecodedMessageHandler<Object?>(patch, null),
      );
      final bridge = NativeSheetBridge.instance..debugIsIOSOverride = true;
      addTearDown(() => bridge.debugIsIOSOverride = null);

      const own = {'icon': 'canoe'};
      final api = _FakeFolderApiService();
      api._folder = {...api._folder, 'meta': own};
      await tester.pumpWidget(
        _buildHarness(
          api: api,
          folders: const [
            Folder(id: 'work', name: 'Work', meta: own),
            Folder(id: 'boats', name: 'Boats'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(overflow);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit Folder'));
      await tester.pump();
      await tester.pump();

      PlatformNativeSheetItem row(PlatformNativeSheetDetail page, String id) =>
          page.items.singleWhere((row) => row.id == id);
      List<String> icons(PlatformNativeSheetDetail page) => [
        for (final option in row(page, 'folder-icon').options) option.id,
      ];
      expect(icons(opened!), contains('canoe'));

      PlatformNativeSheetActionResult saves(String name) =>
          PlatformNativeSheetActionResult(
            actionId: 'save-folder',
            values: {
              'folder-name': name,
              'folder-icon': 'briefcase',
              'folder-emoji': '🔥',
            },
          );
      expect(await bridge.mayConfirmSheet(saves('Boats ')), isFalse);
      final page = patches.single.whole!;
      expect(page.id, opened!.id);
      expect(page.confirmActionId, 'save-folder');
      expect(page.announcement, contains('Boats'));
      expect(row(page, 'folder-name-taken').title, page.announcement);
      // As it was typed, or what is typed on after it would not be kept.
      expect(row(page, 'folder-name').value, 'Boats ');
      expect(row(page, 'folder-icon').value, 'briefcase');
      expect(row(page, 'folder-emoji').value, '🔥');
      expect(icons(page), contains('canoe'));

      expect(await bridge.mayConfirmSheet(saves('Boat shed')), isTrue);
      expect(patches, hasLength(1));
      sheet.complete(<Object?>[saves('Boat shed')]);
      await tester.pumpAndSettle();
      expect(api.lastUpdatedName, 'Boat shed');
      expect(api.lastUpdatedMeta?['icon'], 'fire');
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
