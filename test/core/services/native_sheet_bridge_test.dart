import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';

final _setThemeChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.setTheme',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _presentProfileMenuChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentProfileMenu',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _presentModelSelectorChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentModelSelector',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _updateModelSelectorChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.updateModelSelectorModels',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _updateModelSelectorReasoningChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.updateModelSelectorReasoningEffort',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _requestAppStoreReviewChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.requestAppStoreReview',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    NativeSheetBridge.instance.debugResetThemeCache();
    // The profile menu opens Settings, which the app tells its notices by.
    NativeSheetBridge.instance.debugSettingsSheetOpen = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockDecodedMessageHandler<Object?>(_setThemeChannel, null);
    messenger.setMockDecodedMessageHandler<Object?>(
      _presentProfileMenuChannel,
      null,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      _presentModelSelectorChannel,
      null,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      _updateModelSelectorChannel,
      null,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      _updateModelSelectorReasoningChannel,
      null,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      _requestAppStoreReviewChannel,
      null,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      _applyDetailPatchChannel,
      null,
    );
  });

  test('native sheet theme sends every color role and deduplicates', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    final received = <PlatformNativeSheetTheme>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_setThemeChannel, (
          message,
        ) async {
          received.add(
            (message! as List<Object?>).single! as PlatformNativeSheetTheme,
          );
          return <Object?>[null];
        });

    const theme = NativeSheetThemeConfig(
      isDark: true,
      backgroundArgb: 0xff100f12,
      surfaceArgb: 0xff18161b,
      elevatedSurfaceArgb: 0xff211e24,
      inputArgb: 0xff28242c,
      foregroundArgb: 0xfffaf8fc,
      secondaryForegroundArgb: 0xffc8c1ce,
      iconArgb: 0xffb7afbf,
      borderArgb: 0xff39333e,
      accentArgb: 0xffb998d0,
      accentFillArgb: 0xff8a5fa8,
      destructiveArgb: 0xffff6b6b,
    );

    await NativeSheetBridge.instance.syncTheme(theme);
    await NativeSheetBridge.instance.syncTheme(theme);

    check(received).length.equals(1);
    final platformTheme = received.single;
    check(platformTheme.isDark).isTrue();
    check(platformTheme.backgroundArgb).equals(theme.backgroundArgb);
    check(platformTheme.surfaceArgb).equals(theme.surfaceArgb);
    check(platformTheme.elevatedSurfaceArgb).equals(theme.elevatedSurfaceArgb);
    check(platformTheme.inputArgb).equals(theme.inputArgb);
    check(platformTheme.foregroundArgb).equals(theme.foregroundArgb);
    check(platformTheme.secondaryForegroundArgb)
        .equals(theme.secondaryForegroundArgb);
    check(platformTheme.iconArgb).equals(theme.iconArgb);
    check(platformTheme.borderArgb).equals(theme.borderArgb);
    check(platformTheme.accentArgb).equals(theme.accentArgb);
    check(platformTheme.accentFillArgb).equals(theme.accentFillArgb);
    check(platformTheme.destructiveArgb).equals(theme.destructiveArgb);
  });

  test('native sheet theme resends after a palette change', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_setThemeChannel, (
          message,
        ) async {
          calls += 1;
          return <Object?>[null];
        });

    const first = NativeSheetThemeConfig(
      isDark: false,
      backgroundArgb: 1,
      surfaceArgb: 2,
      elevatedSurfaceArgb: 3,
      inputArgb: 4,
      foregroundArgb: 5,
      secondaryForegroundArgb: 6,
      iconArgb: 7,
      borderArgb: 8,
      accentArgb: 9,
      accentFillArgb: 10,
      destructiveArgb: 11,
    );
    const second = NativeSheetThemeConfig(
      isDark: false,
      backgroundArgb: 12,
      surfaceArgb: 2,
      elevatedSurfaceArgb: 3,
      inputArgb: 4,
      foregroundArgb: 5,
      secondaryForegroundArgb: 6,
      iconArgb: 7,
      borderArgb: 8,
      accentArgb: 9,
      accentFillArgb: 10,
      destructiveArgb: 11,
    );

    await NativeSheetBridge.instance.syncTheme(first);
    await NativeSheetBridge.instance.syncTheme(second);

    check(calls).equals(2);
  });

  test('detail patch sends an explicit subtitle clear instruction', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });

    final applied = await NativeSheetBridge.instance.applyDetailPatch(
      detailId: 'jobs',
      items: const [],
      clearSubtitle: true,
    );

    check(applied).isTrue();
    check(received).isNotNull();
    check(received!.clearSubtitle).isTrue();
    check(received!.subtitle).isNull();
  });

  test('a secure row says which account password it holds, if any', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });

    await NativeSheetBridge.instance.applyDetailPatch(
      detailId: 'password',
      items: [
        ...buildNativePasswordDetail(
          lookupAppLocalizations(const Locale('en')),
          passwordChangeEnabled: true,
        ).items,
        // Any other secret: no role, so it is never offered to be saved.
        const NativeSheetItemConfig(
          id: 'api-key',
          title: 'API Key',
          kind: NativeSheetItemKind.secureTextField,
        ),
      ],
    );

    check({for (final item in received!.items) item.id: item.passwordRole})
        .deepEquals({
          'current-password': 'current',
          'new-password': 'newPassword',
          'confirm-password': 'newPassword',
          'api-key': null,
        });
  });

  test('a row menu item that opens a page names it to the sheet', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });
    const opens = NativeSheetRowAction(
      id: 'push',
      label: 'Push Settings',
      detailId: 'push-target-page:x',
    );
    const sends = NativeSheetRowAction(id: 'sign-out', label: 'Sign Out');

    await NativeSheetBridge.instance.applyDetailPatch(
      detailId: 'accounts',
      items: const [
        NativeSheetItemConfig(
          id: 'account',
          title: 'Ada',
          rowActions: [opens, sends],
        ),
      ],
    );

    check([
      for (final action in received!.items.single.rowActions!) action.detailId,
    ]).deepEquals(['push-target-page:x', null]);
    check(opens.toMap()['detailId']).equals('push-target-page:x');
  });

  test("a page's search field goes to the sheet with the page", () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });
    final page = NativeSheetDetailConfig(
      id: 'tasks',
      title: 'Tasks',
      items: const [NativeSheetItemConfig(id: 'row', title: 'Row')],
      search: const NativeSheetSearchConfig(
        id: 'tasks.search',
        placeholder: 'Search tasks',
        value: 'news',
      ),
    );

    await NativeSheetBridge.instance.applyDetailPatch(
      detailId: page.id,
      items: page.items,
      whole: page,
    );

    final search = received!.whole!.search!;
    check(search.id).equals('tasks.search');
    check(search.placeholder).equals('Search tasks');
    check(search.value).equals('news');
    check(page.toMap()['search']! as Map<String, Object?>)
        .deepEquals(<String, Object?>{
          'id': 'tasks.search',
          'placeholder': 'Search tasks',
          'value': 'news',
        });
  });

  test("a page's month calendar, its bar button's page and a row's symbol "
      'colour go to the sheet with the page', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });
    final page = NativeSheetDetailConfig(
      id: 'month',
      title: 'Calendar',
      trailingActionDetailId: 'new-event',
      trailingActionSfSymbol: 'plus',
      items: const [
        NativeSheetItemConfig(
          id: 'event',
          title: 'Planning',
          symbolColor: 0xFF3366FF,
        ),
        NativeSheetItemConfig(id: 'plain', title: 'Plain'),
      ],
      calendar: const NativeSheetMonthCalendarConfig(
        id: 'grid',
        month: '2026-10-01',
        selectedDay: '2026-10-06',
        marks: [
          NativeSheetCalendarMark(day: '2026-10-06', colors: [0xFF3366FF]),
        ],
      ),
    );

    await NativeSheetBridge.instance.applyDetailPatch(
      detailId: page.id,
      items: page.items,
      whole: page,
    );

    final calendar = received!.whole!.calendar!;
    check(calendar.id).equals('grid');
    check(calendar.month).equals('2026-10-01');
    check(calendar.selectedDay).equals('2026-10-06');
    check(calendar.marks.single.day).equals('2026-10-06');
    check(calendar.marks.single.colors).deepEquals([0xFF3366FF]);
    check({for (final item in received!.items) item.id: item.symbolColor})
        .deepEquals({'event': 0xFF3366FF, 'plain': null});
    check(page.calendar!.monthChangedId).equals('grid:month');
    check(received!.whole!.trailingActionDetailId).equals('new-event');
    check(page.toMap()['trailingActionDetailId']).equals('new-event');
    check(page.calendar!.daySelectedId).equals('grid:day');
  });

  test(
    'a date or time row goes to the sheet as one, with its bounds',
    () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      PlatformNativeSheetApplyDetailPatchRequest? received;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
            message,
          ) async {
            received =
                (message! as List<Object?>).single!
                    as PlatformNativeSheetApplyDetailPatchRequest;
            return <Object?>[true];
          });

      await NativeSheetBridge.instance.applyDetailPatch(
        detailId: 'task',
        items: [
          NativeSheetItemConfig(
            id: 'day',
            title: 'Date',
            kind: NativeSheetItemKind.date,
            value: nativeSheetDateValue(DateTime(2026, 3, 10, 9, 30)),
            min: 1,
            max: 2,
          ),
          NativeSheetItemConfig(
            id: 'time',
            title: 'Time',
            kind: NativeSheetItemKind.time,
            value: nativeSheetDateValue(DateTime(2000, 1, 1, 17, 5)),
          ),
        ],
      );

      final [day, time] = received!.items;
      check(day.kind).equals(PlatformNativeSheetItemKind.date);
      check(day.value).equals('2026-03-10T09:30:00.000');
      check(day.min).equals(1);
      check(day.max).equals(2);
      check(time.kind).equals(PlatformNativeSheetItemKind.time);
      check(time.value).equals('2000-01-01T17:05:00.000');
    },
  );

  test(
    'a diff line reaches the sheet with its change and spoken label',
    () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      addTearDown(() => NativeSheetBridge.instance.debugIsIOSOverride = null);
      PlatformNativeSheetApplyDetailPatchRequest? received;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
            message,
          ) async {
            received =
                (message! as List<Object?>).single!
                    as PlatformNativeSheetApplyDetailPatchRequest;
            return <Object?>[true];
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockDecodedMessageHandler<Object?>(
              _applyDetailPatchChannel,
              null,
            ),
      );

      await NativeSheetBridge.instance.applyDetailPatch(
        detailId: 'diff',
        items: [
          NativeSheetItemConfig(
            id: 'line',
            title: 'Pack a towel.',
            subtitle: 'Removed: Pack a towel.',
            kind: NativeSheetItemKind.diffLine,
            value: NativeSheetDiffLine.removed.name,
          ),
        ],
      );

      final [line] = received!.items;
      check(line.kind).equals(PlatformNativeSheetItemKind.diffLine);
      check(line.value).equals('removed');
      check(line.subtitle).equals('Removed: Pack a towel.');
    },
  );

  test('a row of code reaches the sheet as code, with its source', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    addTearDown(() => NativeSheetBridge.instance.debugIsIOSOverride = null);
    PlatformNativeSheetApplyDetailPatchRequest? received;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          received =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetApplyDetailPatchRequest;
          return <Object?>[true];
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(
            _applyDetailPatchChannel,
            null,
          ),
    );

    await NativeSheetBridge.instance.applyDetailPatch(
      detailId: 'source',
      items: [
        NativeSheetItemConfig(
          id: 'code',
          title: 'Python Source',
          kind: NativeSheetItemKind.code,
          value: 'class Tools:\n    pass\n',
          disabled: true,
        ),
      ],
    );

    final [row] = received!.items;
    check(row.kind).equals(PlatformNativeSheetItemKind.code);
    check(row.value).equals('class Tools:\n    pass\n');
    check(row.disabled).equals(true);
  });

  group('NativeSheetBridge.updateProfile', () {
    const channel = MethodChannel(NativeSheetBridge.nativeSheetChannelName);
    const profile = NativeProfileSheetUser(
      displayName: 'Ada',
      email: 'ada@example.com',
      initials: 'A',
      bio: 'Hello',
      gender: 'female',
      dateOfBirth: '1990-01-01',
      profileImageUrl: '/avatar.png',
    );

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('hands the open sheet the refreshed profile fields', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      MethodCall? received;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            received = call;
            return true;
          });

      final updated = await NativeSheetBridge.instance.updateProfile(profile);

      check(updated).isTrue();
      check(received!.method).equals('updateProfile');
      final arguments = received!.arguments as Map<Object?, Object?>;
      check(arguments['displayName']).equals('Ada');
      check(arguments['bio']).equals('Hello');
      check(arguments['gender']).equals('female');
      check(arguments['dateOfBirth']).equals('1990-01-01');
      check(arguments['profileImageUrl']).equals('/avatar.png');
    });

    test('reports false when no sheet takes it or the call fails', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async => false);
      check(await NativeSheetBridge.instance.updateProfile(profile)).isFalse();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (_) async => throw PlatformException(code: 'boom'),
          );
      check(await NativeSheetBridge.instance.updateProfile(profile)).isFalse();
    });

    test('does not send off iOS', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = false;
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async {
            calls++;
            return true;
          });

      check(await NativeSheetBridge.instance.updateProfile(profile)).isFalse();
      check(calls).equals(0);
    });
  });

  test(
    'detail patches carry optional reorder metadata through Pigeon',
    () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      PlatformNativeSheetApplyDetailPatchRequest? received;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
            message,
          ) async {
            received =
                (message! as List<Object?>).single!
                    as PlatformNativeSheetApplyDetailPatchRequest;
            return <Object?>[true];
          });
      await NativeSheetBridge.instance.applyDetailPatch(
        detailId: 'message-actions',
        items: const [],
        sections: const [
          NativeSheetSectionConfig(
            reorderActionId: 'message-actions-reorder',
            items: [
              NativeSheetItemConfig(id: 'message-action:copy', title: 'Copy'),
            ],
          ),
        ],
      );
      expect(
        received!.sections.single.reorderActionId,
        'message-actions-reorder',
      );
    },
  );

  test('detail patch rejects mixed flat and sectioned content', () async {
    await expectLater(
      NativeSheetBridge.instance.applyDetailPatch(
        detailId: 'mixed',
        items: const [NativeSheetItemConfig(id: 'item', title: 'Item')],
        sections: const [
          NativeSheetSectionConfig(
            title: 'Section',
            items: [NativeSheetItemConfig(id: 'nested', title: 'Nested')],
          ),
        ],
      ),
      throwsArgumentError,
    );
  });

  test(
    'voice filter metadata reaches both native selector entry points',
    () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const option = NativeSheetOptionConfig(
        id: 'maple',
        label: 'Maple',
        filterGroup: 'English',
      );
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentOptionsSelector',
        NativeSheetHostApi.pigeonChannelCodec,
      );
      PlatformNativeSheetOptionsSelectorRequest? received;
      messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
        received =
            (message! as List<Object?>).single!
                as PlatformNativeSheetOptionsSelectorRequest;
        return <Object?>[null];
      });
      addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(channel, null),
      );
      await NativeSheetBridge.instance.presentOptionsSelector(
        title: 'Voices',
        options: [option],
        filterAllLabel: 'All',
      );
      expect(received!.filterAllLabel, 'All');
      expect(received!.options.single.filterGroup, 'English');

      // The profile sheet uses the same metadata via a searchable picker item.
      final updates = <PlatformNativeSheetApplyDetailPatchRequest>[];
      messenger.setMockDecodedMessageHandler<Object?>(
        _applyDetailPatchChannel,
        (message) async {
          updates.add(
            (message! as List<Object?>).single!
                as PlatformNativeSheetApplyDetailPatchRequest,
          );
          return <Object?>[true];
        },
      );
      addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(
          _applyDetailPatchChannel,
          null,
        ),
      );
      await NativeSheetBridge.instance.applyDetailPatch(
        detailId: 'voices',
        items: const [
          NativeSheetItemConfig(
            id: 'voice',
            title: 'Voice',
            kind: NativeSheetItemKind.searchablePicker,
            options: [option],
            filterAllLabel: 'All',
          ),
        ],
      );
      final item = updates.single.items.single;
      expect(item.filterAllLabel, 'All');
      expect(item.options.single.filterGroup, 'English');
      expect(option.toMap()['filterGroup'], 'English');
      expect(
        const NativeSheetItemConfig(id: 'plain', title: 'Plain').toMap(),
        isNot(contains('filterAllLabel')),
      );
    },
  );

  test('sheet item serializes generic dismiss action metadata', () {
    const item = NativeSheetItemConfig(
      id: 'workspace-row',
      title: 'Workspace',
      dismissOnSelect: true,
      actionId: 'open-workspace',
      actionValue: 'models',
    );

    check(item.toMap()).deepEquals({
      'id': 'workspace-row',
      'title': 'Workspace',
      'subtitle': null,
      'sfSymbol': 'circle',
      'destructive': false,
      'dismissOnSelect': true,
      'actionId': 'open-workspace',
      'actionValue': 'models',
      'url': null,
      'kind': 'navigation',
      'value': null,
      'placeholder': null,
      'options': <Object?>[],
    });
  });

  test('sheet item serializes a branded icon asset', () {
    const item = NativeSheetItemConfig(
      id: 'hermes',
      title: 'Hermes Agent',
      sfSymbol: 'sparkles',
      iconAsset: 'assets/icons/hermes_agent.png',
    );

    check(item.toMap()['iconAsset']).equals('assets/icons/hermes_agent.png');
  });

  test('sign-out item serializes native checkbox copy', () {
    const item = NativeSheetItemConfig(
      id: 'sign-out',
      title: 'Sign Out',
      subtitle: 'End your session',
      placeholder: 'Clears preferences and connections.',
      destructive: true,
      options: [
        NativeSheetOptionConfig(
          id: 'keep-server-details',
          label: 'Keep server details',
          subtitle: 'Tokens are deleted',
        ),
      ],
    );

    final payload = item.toMap();
    check(payload['placeholder']).equals('Clears preferences and connections.');
    check(payload['destructive']).equals(true);
    check(payload['options'] as List<Object?>).deepEquals([
      {
        'id': 'keep-server-details',
        'label': 'Keep server details',
        'subtitle': 'Tokens are deleted',
        'sfSymbol': null,
        'enabled': true,
        'destructive': false,
        'ancestorHasMoreSiblings': <bool>[],
        'showBranch': false,
        'hasMoreSiblings': false,
      },
    ]);
  });

  test(
    'text editor changes are opt-in and use the existing control stream',
    () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentTextEditor',
        NativeSheetHostApi.pigeonChannelCodec,
      );
      final received = <PlatformNativeSheetTextEditorRequest>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
        received.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetTextEditorRequest,
        );
        return <Object?>[null];
      });
      addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(channel, null),
      );
      await NativeSheetBridge.instance.presentTextEditor(
        title: 'Example',
        value: 'First',
      );
      await NativeSheetBridge.instance.presentTextEditor(
        title: 'Example',
        value: 'Second',
        valueId: 'example-input',
        emitChanges: true,
      );
      expect(received.map((request) => request.emitChanges), [false, true]);
      final event = NativeSheetBridge.instance.events
          .where((event) => event is NativeSheetControlChanged)
          .cast<NativeSheetControlChanged>()
          .first;
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'example-input',
          value: 'Updated input',
        ),
      );
      final changed = await event;
      expect(changed.id, 'example-input');
      expect(changed.value, 'Updated input');
    },
  );

  test('native sign-out publishes the selected retention value', () async {
    final event = NativeSheetBridge.instance.events
        .where((event) => event is NativeSheetControlChanged)
        .cast<NativeSheetControlChanged>()
        .first;

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(id: 'sign-out', value: false),
    );

    final signOut = await event;
    check(signOut.id).equals('sign-out');
    check(signOut.value).equals(false);
  });

  test('profile menu propagates item metadata to platform', () async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockDecodedMessageHandler<Object?>(
      _presentProfileMenuChannel,
      (message) async {
        final args = message! as List<Object?>;
        final config = args.single as PlatformNativeProfileSheetConfig;
        check(config.profile.avatarIsTemplate).isTrue();
        final item = config.sections.single.items.single;
        check(item.dismissOnSelect).isTrue();
        check(item.actionId).equals('open-workspace');
        check(item.actionValue).equals('models');
        check(item.iconAsset).equals('assets/icons/hermes_agent.png');
        return wrapResponse(result: true);
      },
    );

    final presented = await NativeSheetBridge.instance.presentProfileMenu(
      const NativeProfileSheetConfig(
        profile: NativeProfileSheetUser(
          displayName: 'User',
          email: 'user@example.com',
          initials: 'U',
          avatarIsTemplate: true,
        ),
        editProfileLabel: 'Edit',
        menuItems: [],
        detailSheets: [],
        sections: [
          NativeSheetSectionConfig(
            items: [
              NativeSheetItemConfig(
                id: 'workspace-row',
                title: 'Workspace',
                dismissOnSelect: true,
                actionId: 'open-workspace',
                actionValue: 'models',
                iconAsset: 'assets/icons/hermes_agent.png',
              ),
            ],
          ),
        ],
      ),
    );

    check(presented).isTrue();
  });

  group('NativeSheetBridge.requestAppStoreReview', () {
    test('forwards native result on iOS', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls = 0;
      messenger.setMockDecodedMessageHandler<Object?>(
        _requestAppStoreReviewChannel,
        (message) async {
          calls += 1;
          return wrapResponse(result: true);
        },
      );

      final requested = await NativeSheetBridge.instance
          .requestAppStoreReview();

      check(requested).isTrue();
      check(calls).equals(1);
    });

    test('preserves native false result on iOS', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _requestAppStoreReviewChannel,
        (message) async => wrapResponse(result: false),
      );

      final requested = await NativeSheetBridge.instance
          .requestAppStoreReview();

      check(requested).isFalse();
    });

    test('converts platform errors to false', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _requestAppStoreReviewChannel,
        (message) async =>
            wrapResponse(error: PlatformException(code: 'NO_FOREGROUND_SCENE')),
      );

      final requested = await NativeSheetBridge.instance
          .requestAppStoreReview();

      check(requested).isFalse();
    });

    test('does not send a platform message off iOS', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls = 0;
      messenger.setMockDecodedMessageHandler<Object?>(
        _requestAppStoreReviewChannel,
        (message) async {
          calls += 1;
          return wrapResponse(result: true);
        },
      );

      final requested = await NativeSheetBridge.instance
          .requestAppStoreReview();

      check(requested).isFalse();
      check(calls).equals(0);
    });
  });

  group('NativeSheetBridge.presentModelSelector', () {
    test(
      'failed overlapping selector call restores active pin handler',
      () async {
        NativeSheetBridge.instance.debugIsIOSOverride = true;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final firstPresentation = Completer<dynamic>();
        var presentCalls = 0;
        final firstPins = <String>[];
        final secondPins = <String>[];

        messenger.setMockDecodedMessageHandler<Object?>(
          _presentModelSelectorChannel,
          (message) async {
            final args = message! as List<Object?>;
            final request =
                args.single as PlatformNativeSheetModelSelectorRequest;
            presentCalls += 1;
            if (presentCalls == 1) {
              check(request.presentationId).equals('presentation-a');
              check(request.models.single.tags).deepEquals(['tag-a']);
              check(request.models.single.avatarBytes!.toList())
                  .deepEquals([1, 2, 3]);
              await firstPresentation.future;
              return wrapResponse(result: null);
            }
            check(request.presentationId).equals('presentation-b');
            check(request.models.single.tags).deepEquals(['tag-b']);
            return wrapResponse(
              error: PlatformException(code: 'ALREADY_PRESENTING'),
            );
          },
        );

        final firstFuture = NativeSheetBridge.instance.presentModelSelector(
          presentationId: 'presentation-a',
          title: 'Models',
          models: [
            NativeSheetModelOption(
              id: 'model-a',
              name: 'A',
              avatarBytes: Uint8List.fromList([1, 2, 3]),
              tags: ['tag-a'],
            ),
          ],
          onTogglePinned: (modelId) async {
            firstPins.add(modelId);
          },
        );
        await Future<void>.delayed(Duration.zero);

        final secondResult = await NativeSheetBridge.instance
            .presentModelSelector(
              presentationId: 'presentation-b',
              title: 'Models again',
              models: const [
                NativeSheetModelOption(
                  id: 'model-b',
                  name: 'B',
                  tags: ['tag-b'],
                ),
              ],
              onTogglePinned: (modelId) async {
                secondPins.add(modelId);
              },
            );

        check(secondResult).isNull();
        NativeSheetBridge.instance.onModelPinToggled(
          PlatformNativeSheetModelPinToggledEvent(modelId: 'model-a'),
        );
        await Future<void>.delayed(Duration.zero);

        check(firstPins).deepEquals(['model-a']);
        check(secondPins).isEmpty();

        firstPresentation.complete(null);
        await firstFuture;
      },
    );

    test('model control picks reach the open selector, and only it', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final firstPresentation = Completer<dynamic>();
      var presentCalls = 0;
      final firstPicks = <String>[];
      final secondPicks = <String>[];
      PlatformNativeSheetModelSelectorRequest? firstRequest;

      messenger.setMockDecodedMessageHandler<Object?>(
        _presentModelSelectorChannel,
        (message) async {
          final args = message! as List<Object?>;
          presentCalls += 1;
          if (presentCalls == 1) {
            firstRequest =
                args.single as PlatformNativeSheetModelSelectorRequest;
            await firstPresentation.future;
            return wrapResponse(result: null);
          }
          return wrapResponse(
            error: PlatformException(code: 'ALREADY_PRESENTING'),
          );
        },
      );

      final firstFuture = NativeSheetBridge.instance.presentModelSelector(
        presentationId: 'presentation-a',
        title: 'Models',
        models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
        modelControls: [
          PlatformNativeSheetModelControl(
            key: 'reasoning_effort',
            title: 'Effort',
            value: 'medium',
            options: const ['low', 'medium'],
            labels: const {'low': 'Low', 'medium': 'Medium'},
          ),
        ],
        modelControlDefaultTitle: 'Default',
        onModelControlChanged: (key, value) async {
          firstPicks.add('$key=$value');
        },
      );
      await Future<void>.delayed(Duration.zero);
      check(firstRequest!.modelControls.single.options)
          .deepEquals(['low', 'medium']);
      check(firstRequest!.modelControlDefaultTitle).equals('Default');

      // A second selector the platform refuses leaves the first one's.
      await NativeSheetBridge.instance.presentModelSelector(
        presentationId: 'presentation-b',
        title: 'Models again',
        models: const [NativeSheetModelOption(id: 'model-b', name: 'B')],
        onModelControlChanged: (key, value) async {
          secondPicks.add('$key=$value');
        },
      );
      NativeSheetBridge.instance.onModelControlChanged(
        PlatformNativeSheetModelControlChangedEvent(
          key: 'reasoning_effort',
          value: 'low',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      check(firstPicks).deepEquals(['reasoning_effort=low']);
      check(secondPicks).isEmpty();

      firstPresentation.complete(null);
      await firstFuture;
      NativeSheetBridge.instance.onModelControlChanged(
        PlatformNativeSheetModelControlChangedEvent(
          key: 'reasoning_effort',
          value: 'medium',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      check(firstPicks).deepEquals(['reasoning_effort=low']);
    });

    test(
      'successful selector clears a previously active effort handler',
      () async {
        NativeSheetBridge.instance.debugIsIOSOverride = true;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final firstPresentation = Completer<dynamic>();
        var presentCalls = 0;
        final firstEfforts = <String>[];
        final secondEfforts = <String>[];

        messenger.setMockDecodedMessageHandler<Object?>(
          _presentModelSelectorChannel,
          (message) async {
            presentCalls += 1;
            if (presentCalls == 1) {
              await firstPresentation.future;
            }
            return wrapResponse(result: null);
          },
        );

        final firstFuture = NativeSheetBridge.instance.presentModelSelector(
          presentationId: 'presentation-a',
          title: 'Models',
          models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
          onReasoningEffortChanged: (value) async {
            firstEfforts.add(value);
          },
        );
        await Future<void>.delayed(Duration.zero);

        await NativeSheetBridge.instance.presentModelSelector(
          presentationId: 'presentation-b',
          title: 'Models again',
          models: const [NativeSheetModelOption(id: 'model-b', name: 'B')],
          onReasoningEffortChanged: (value) async {
            secondEfforts.add(value);
          },
        );
        NativeSheetBridge.instance.onReasoningEffortChanged(
          PlatformNativeSheetReasoningEffortChangedEvent(value: 'high'),
        );
        await Future<void>.delayed(Duration.zero);

        check(firstEfforts).isEmpty();
        check(secondEfforts).isEmpty();

        firstPresentation.complete(null);
        await firstFuture;
      },
    );

    test('updates change the selector on screen, and only it', () async {
      final bridge = NativeSheetBridge.instance..debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final open = {'a': Completer<dynamic>(), 'b': Completer<dynamic>()};
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentModelSelectorChannel,
        (message) {
          final request =
              (message! as List<Object?>).single!
                  as PlatformNativeSheetModelSelectorRequest;
          return open[request.presentationId]!.future;
        },
      );
      final hydrated = <List<Object?>>[];
      messenger.setMockDecodedMessageHandler<Object?>(
        _updateModelSelectorChannel,
        (message) async {
          hydrated.add(message! as List<Object?>);
          return wrapResponse(empty: true);
        },
      );
      final efforts = <Object?>[];
      final sending = Completer<void>();
      final answer = Completer<dynamic>();
      messenger.setMockDecodedMessageHandler<Object?>(
        _updateModelSelectorReasoningChannel,
        (message) {
          efforts.add((message! as List<Object?>).first);
          sending.complete();
          return answer.future;
        },
      );
      final picks = <String>[];
      Future<String?> present(String id) => bridge.presentModelSelector(
        presentationId: id,
        title: 'Models',
        models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
        onReasoningEffortChanged: (value) async => picks.add('$id=$value'),
      );
      Future<void> models(String id) => bridge.updateModelSelectorModels([
        NativeSheetModelOption(
          id: 'model-a',
          name: 'A',
          avatarBytes: Uint8List.fromList([4, 5, 6]),
        ),
      ], presentationId: id);
      Future<void> effort(String id) =>
          bridge.updateModelSelectorReasoningEffort(
            presentationId: id,
            value: 'low',
            options: const ['low'],
            allowsCustom: true,
            onReasoningEffortChanged: (value) async => picks.add('old=$value'),
          );

      final first = present('a');
      await models('a');
      check(hydrated.single.first).equals('a');
      final model =
          (hydrated.single[1]! as List<Object?>).single!
              as PlatformNativeSheetModelOption;
      check(model.avatarBytes!.toList()).deepEquals([4, 5, 6]);

      // One is on its way and one waits behind it as the selector closes and
      // the next one opens.
      final sent = effort('a');
      final waiting = effort('a');
      await sending.future;
      open['a']!.complete(wrapResponse(result: null));
      await first;
      final second = present('b');
      answer.complete(wrapResponse(empty: true));
      await Future.wait([sent, waiting, effort('a'), models('a')]);
      check(efforts).deepEquals(['a']);
      check(hydrated).length.equals(1);

      bridge.onReasoningEffortChanged(
        PlatformNativeSheetReasoningEffortChangedEvent(value: 'high'),
      );
      check(picks).deepEquals(['b=high']);
      open['b']!.complete(wrapResponse(result: null));
      await second;
    });

    test('effort hydration updates controls and installs callback', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final presentation = Completer<dynamic>();
      final changed = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentModelSelectorChannel,
        (_) => presentation.future,
      );
      messenger.setMockDecodedMessageHandler<Object?>(
        _updateModelSelectorReasoningChannel,
        (message) async {
          final args = message! as List<Object?>;
          check(args[0]).equals('presentation-current');
          check(args[1]).equals('vendor_ultra');
          check(args[2]! as List<Object?>)
              .deepEquals(['automatic', 'vendor_ultra']);
          check(args[3]).equals(true);
          return wrapResponse(empty: true);
        },
      );
      final presented = NativeSheetBridge.instance.presentModelSelector(
        presentationId: 'presentation-current',
        title: 'Models',
        models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
      );
      await Future<void>.delayed(Duration.zero);

      await NativeSheetBridge.instance.updateModelSelectorReasoningEffort(
        presentationId: 'presentation-current',
        value: 'vendor_ultra',
        options: const ['automatic', 'vendor_ultra'],
        allowsCustom: true,
        onReasoningEffortChanged: (value) async => changed.add(value),
      );
      NativeSheetBridge.instance.onReasoningEffortChanged(
        PlatformNativeSheetReasoningEffortChangedEvent(value: 'vendor_ultra'),
      );
      await Future<void>.delayed(Duration.zero);

      check(changed).deepEquals(['vendor_ultra']);
      presentation.complete(wrapResponse(result: null));
      await presented;
    });

    test('effort updates serialize before rollback', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final presentation = Completer<dynamic>();
      final firstUpdate = Completer<dynamic>();
      final initialChanges = <String>[];
      final olderChanges = <String>[];
      final newerChanges = <String>[];
      var updateCalls = 0;
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentModelSelectorChannel,
        (_) => presentation.future,
      );
      messenger.setMockDecodedMessageHandler<Object?>(
        _updateModelSelectorReasoningChannel,
        (_) async {
          updateCalls += 1;
          if (updateCalls == 1) return firstUpdate.future;
          return wrapResponse(empty: true);
        },
      );
      final presented = NativeSheetBridge.instance.presentModelSelector(
        presentationId: 'presentation-current',
        title: 'Models',
        models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
        onReasoningEffortChanged: (value) async => initialChanges.add(value),
      );
      await Future<void>.delayed(Duration.zero);
      final older = NativeSheetBridge.instance
          .updateModelSelectorReasoningEffort(
            presentationId: 'presentation-current',
            value: 'vendor_ultra',
            options: const ['automatic', 'vendor_ultra'],
            allowsCustom: true,
            onReasoningEffortChanged: (value) async => olderChanges.add(value),
          );
      await Future<void>.delayed(Duration.zero);
      final newer = NativeSheetBridge.instance
          .updateModelSelectorReasoningEffort(
            presentationId: 'presentation-current',
            value: 'vendor_ultra',
            options: const ['automatic', 'vendor_ultra'],
            allowsCustom: true,
            onReasoningEffortChanged: (value) async => newerChanges.add(value),
          );
      await Future<void>.delayed(Duration.zero);
      check(updateCalls).equals(1);
      firstUpdate.complete(
        wrapResponse(error: PlatformException(code: 'STALE_UPDATE')),
      );
      await older;
      await newer;
      check(updateCalls).equals(2);
      NativeSheetBridge.instance.onReasoningEffortChanged(
        PlatformNativeSheetReasoningEffortChangedEvent(value: 'vendor_ultra'),
      );
      await Future<void>.delayed(Duration.zero);

      check(initialChanges).isEmpty();
      check(olderChanges).isEmpty();
      check(newerChanges).deepEquals(['vendor_ultra']);
      presentation.complete(wrapResponse(result: null));
      await presented;
    });

    test('two failed effort updates restore committed callback', () async {
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final presentation = Completer<dynamic>();
      final initialChanges = <String>[];
      final failedChanges = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentModelSelectorChannel,
        (_) => presentation.future,
      );
      messenger.setMockDecodedMessageHandler<Object?>(
        _updateModelSelectorReasoningChannel,
        (_) async =>
            wrapResponse(error: PlatformException(code: 'UPDATE_FAILED')),
      );
      final presented = NativeSheetBridge.instance.presentModelSelector(
        presentationId: 'presentation-current',
        title: 'Models',
        models: const [NativeSheetModelOption(id: 'model-a', name: 'A')],
        onReasoningEffortChanged: (value) async => initialChanges.add(value),
      );
      await Future<void>.delayed(Duration.zero);

      await Future.wait([
        NativeSheetBridge.instance.updateModelSelectorReasoningEffort(
          presentationId: 'presentation-current',
          value: 'medium',
          options: const ['automatic', 'medium'],
          allowsCustom: true,
          onReasoningEffortChanged: (value) async => failedChanges.add(value),
        ),
        NativeSheetBridge.instance.updateModelSelectorReasoningEffort(
          presentationId: 'presentation-current',
          value: 'high',
          options: const ['automatic', 'high'],
          allowsCustom: true,
          onReasoningEffortChanged: (value) async => failedChanges.add(value),
        ),
      ]);
      NativeSheetBridge.instance.onReasoningEffortChanged(
        PlatformNativeSheetReasoningEffortChangedEvent(value: 'low'),
      );
      await Future<void>.delayed(Duration.zero);

      check(initialChanges).deepEquals(['low']);
      check(failedChanges).isEmpty();
      presentation.complete(wrapResponse(result: null));
      await presented;
    });
  });

  group('resolveGroupedSheetColors', () {
    const white = Color(0xFFFFFFFF);

    test('puts white cards on the tinted page when the card is tinted', () {
      // Conduit light: white page, tinted card.
      const tinted = Color(0xFFF4F4F4);
      check(resolveGroupedSheetColors(page: white, card: tinted))
          .equals((tinted, white));
    });

    test('keeps palettes that already tint the page', () {
      // Catppuccin light: tinted page, white card.
      const tinted = Color(0xFFEFF1F5);
      check(resolveGroupedSheetColors(page: tinted, card: white))
          .equals((tinted, white));
    });

    test('lifts cards onto the popover when page and card match', () {
      // T3 Chat light: page and card share one tinted color.
      const tinted = Color(0xFFFAF5FA);
      check(
        resolveGroupedSheetColors(page: tinted, card: tinted, popover: white),
      ).equals((tinted, white));
    });
  });
}
