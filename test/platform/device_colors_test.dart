import 'package:checks/checks.dart';
import 'package:conduit/platform/device_colors.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_theme/conduit_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.cogwheel.conduit/platform_environment');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  Int32List? colors;

  Int32List wallpaper(int color) =>
      Int32List.fromList(List.filled(kDeviceToneCount, 0xFF000000 | color));

  ProviderContainer app() {
    final container = ProviderContainer(
      overrides: [
        hiveBoxesOpenerProvider.overrideWithValue(
          () => throw StateError('not needed'),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    messenger.setMockMethodCallHandler(channel, (call) async => colors);
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    PreferencesStore.debugReset();
  });

  test('the app follows a new wallpaper as it comes back', () async {
    await PreferencesStore.put(PreferenceKeys.themePalette, kDevicePaletteId);
    final container = app();
    int background() => container
        .read(appThemePaletteProvider)
        .light
        .background
        .toARGB32();

    colors = wallpaper(0x112233);
    final device = DeviceColors(container, await readDeviceColors());
    check(background()).equals(0xFF112233);

    colors = wallpaper(0x445566);
    await device.resumed();
    check(background()).equals(0xFF445566);

    // With the app on screen, Android's word brings it.
    colors = wallpaper(0x778899);
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('configurationChanged')),
      (_) {},
    );
    check(background()).equals(0xFF778899);

    // One read that fails is no other wallpaper.
    colors = null;
    await device.resumed();
    check(background()).equals(0xFF778899);
  });

  test('a phone without them shows the default, and keeps the choice', () async {
    await PreferencesStore.put(PreferenceKeys.themePalette, kDevicePaletteId);
    final container = app();
    colors = null;
    DeviceColors(container, await readDeviceColors());
    check(container.read(appThemePaletteProvider).id)
        .equals(kDefaultPalette.id);
    check(PreferencesStore.getString(PreferenceKeys.themePalette))
        .equals(kDevicePaletteId);
  });
}
