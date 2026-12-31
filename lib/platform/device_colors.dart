import 'package:conduit_core/features/settings_pages/device_palette_provider.dart';
import 'package:conduit_theme/conduit_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:riverpod/riverpod.dart';

import 'touch_exploration.dart';

const _channel = MethodChannel('app.cogwheel.conduit/platform_environment');

/// The colours Android makes from the wallpaper or the theme, in the order
/// [devicePalette] takes them. Empty before Android 12, and everywhere else.
Future<List<int>> readDeviceColors() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return const [];
  try {
    return await _channel.invokeMethod<Int32List>('deviceColors') ?? const [];
  } catch (_) {
    return const [];
  }
}

/// Shows the device's colours, and reads them again as the app comes back
/// ([resumed]) and as Android says that something changed: a wallpaper can
/// change while the app is on screen, too.
final class DeviceColors {
  DeviceColors(this._container, this._shown) {
    _show();
    _channel.setMethodCallHandler((call) async {
      if (tellsTouchExploration(call)) return;
      if (call.method == 'configurationChanged') await resumed();
    });
  }

  final ProviderContainer _container;
  List<int> _shown;

  Future<void> resumed() async {
    final now = await readDeviceColors();
    // One that can't be read now is no other wallpaper.
    if (now.isEmpty || listEquals(now, _shown)) return;
    _shown = now;
    _show();
  }

  void _show() => _container
      .read(devicePaletteProvider.notifier)
      .show(devicePalette(_shown));
}
