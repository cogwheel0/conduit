import 'package:conduit_theme/conduit_theme.dart';
import 'package:riverpod/riverpod.dart';

/// The palette of the device's own colours, where it has any: the host reads
/// them. The Appearance page offers it, and takes it, only then.
final devicePaletteProvider =
    NotifierProvider<DevicePaletteNotifier, ThemePalette?>(
      DevicePaletteNotifier.new,
    );

class DevicePaletteNotifier extends Notifier<ThemePalette?> {
  @override
  ThemePalette? build() => null;

  void show(ThemePalette? palette) => state = palette;
}
