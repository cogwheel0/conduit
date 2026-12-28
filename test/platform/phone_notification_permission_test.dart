import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_cover.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart'
    show NativeSheetHostApi;
import 'package:conduit/platform/phone_notification_permission.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show PlatformUiCapabilities;
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:mocktail/mocktail.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../support/attached_router.dart';

class _Permissions extends Mock
    with MockPlatformInterfaceMixin
    implements PermissionHandlerPlatform {}

void main() {
  late _Permissions system;
  late PermissionHandlerPlatform original;
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    original = PermissionHandlerPlatform.instance;
    PermissionHandlerPlatform.instance = system = _Permissions();
  });
  tearDown(() {
    PermissionHandlerPlatform.instance = original;
    PreferencesStore.debugReset();
    debugDefaultTargetPlatformOverride = null;
  });

  const allowed = NotificationPermission.allowed;
  const refused = NotificationPermission.refused;
  const notAsked = NotificationPermission.notAsked;
  for (final (platform, status, rationale, before, after) in [
    (TargetPlatform.iOS, PermissionStatus.denied, false, notAsked, notAsked),
    (
      TargetPlatform.iOS,
      PermissionStatus.permanentlyDenied,
      false,
      refused,
      refused,
    ),
    (TargetPlatform.iOS, PermissionStatus.provisional, false, allowed, allowed),
    // Android reads the same before it asked and once it was refused for good.
    (TargetPlatform.android, PermissionStatus.denied, false, notAsked, refused),
    // Asked by a version that did not note it.
    (TargetPlatform.android, PermissionStatus.denied, true, refused, refused),
    (TargetPlatform.android, PermissionStatus.granted, false, allowed, allowed),
  ]) {
    test(
      '${platform.name}, ${status.name}${rationale ? ', refused once' : ''}: '
      '${before.name}, and ${after.name} once asked',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        when(() => system.checkPermissionStatus(Permission.notification))
            .thenAnswer((_) async => status);
        when(
          () => system.shouldShowRequestPermissionRationale(
            Permission.notification,
          ),
        ).thenAnswer((_) async => rationale);
        final phone = PhoneNotificationPermission(ask: () async {});
        check(await phone.current()).equals(before);
        await phone.request();
        check(await phone.current()).equals(after);
      },
    );
  }

  // There is no question before Android 13 (API 33).
  for (final (sdk, answer) in [(32, refused), (33, notAsked)]) {
    test('Android API $sdk, denied and never asked: ${answer.name}', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      PlatformUiCapabilities.debugAndroidSdkIntOverride = sdk;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      when(() => system.checkPermissionStatus(Permission.notification))
          .thenAnswer((_) async => PermissionStatus.denied);
      when(
        () => system.shouldShowRequestPermissionRationale(
          Permission.notification,
        ),
      ).thenAnswer((_) async => false);
      final phone = PhoneNotificationPermission(ask: () async {});
      check(await phone.current()).equals(answer);
    });
  }

  testWidgets('the question waits for a sheet to close, and where asked for '
      'the keyboard, but not for ever', (tester) async {
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      routes: [GoRoute(path: '/', builder: (_, _) => const SizedBox())],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final phone = PhoneNotificationPermission(ask: () async {});
    bool? calm;
    Future<void> ask({required bool keyboardDown}) async {
      calm = null;
      unawaited(
        phone.calm(keyboardDown: keyboardDown).then((value) => calm = value),
      );
      await tester.pump();
      await tester.pump();
    }

    await ask(keyboardDown: true);
    check(calm).equals(true);

    unawaited(
      ThemedSheets.showCustom<void>(
        context: NavigationService.context!,
        builder: (_) => const SizedBox(height: 80),
      ),
    );
    await tester.pumpAndSettle();
    await ask(keyboardDown: true);
    check(calm).isNull();
    NavigationService.navigator!.pop();
    await tester.pumpAndSettle();
    check(calm).equals(true);

    // The iPhone's native sheets, which no route of the app's tells of:
    // Settings, and one that answers, as every other does.
    final sheets = NativeSheetBridge.instance..debugIsIOSOverride = true;
    addTearDown(
      () => sheets
        ..debugIsIOSOverride = null
        ..debugSettingsSheetOpen = false,
    );
    sheets.debugSettingsSheetOpen = true;
    await ask(keyboardDown: false);
    check(calm).isNull();
    sheets.onDismissed();
    await tester.pump();
    await tester.pump();
    check(calm).equals(true);

    final picker = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentOptionsSelector',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final picked = Completer<List<Object?>>();
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockDecodedMessageHandler<Object?>(picker, (_) => picked.future);
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(picker, null),
    );
    final picking = sheets.presentOptionsSelector(
      title: 'Voice',
      options: const [NativeSheetOptionConfig(id: 'a', label: 'A')],
    );
    await ask(keyboardDown: false);
    check(calm).isNull();
    picked.complete(<Object?>['a']);
    check(await picking).equals('a');
    await tester.pump();
    await tester.pump();
    // Answered, but still sliding away.
    check(calm).isNull();
    await tester.pump(NativeSheetCover.leaving);
    await tester.pump();
    check(calm).equals(true);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await ask(keyboardDown: false);
    check(calm).equals(true);
    await ask(keyboardDown: true);
    check(calm).isNull();
    tester.view.resetViewInsets();
    await tester.pump();
    await tester.pump();
    check(calm).equals(true);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await ask(keyboardDown: true);
    await tester.pump(const Duration(seconds: 10));
    check(calm).equals(false);
  });
}
