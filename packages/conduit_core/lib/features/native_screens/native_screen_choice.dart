import '../../persistence/persistence_keys.dart';
import '../../persistence/preferences_store.dart';

/// Whether this build carries native screens:
/// `--dart-define=CONDUIT_NATIVE_SCREENS=true`, with
/// `ios/Flutter/NativeScreens.xcconfig` for the Xcode side (an Xcode build
/// phase refuses a build where the two disagree). Const, so a build without
/// it leaves out everything behind it.
const bool kNativeScreensBuilt = bool.fromEnvironment('CONDUIT_NATIVE_SCREENS');

/// A Flutter screen with a native one the person may choose instead.
final class NativeScreenEntry {
  const NativeScreenEntry(this.id);

  /// Kept in [PreferenceKeys.nativeScreens]: never renamed.
  final String id;
}

/// The screens that may be native.
const List<NativeScreenEntry> nativeScreenEntries = [];

/// Whether native screens are offered here: on an iPhone, in a build with
/// them. An iPad, the iPhone app on a Mac and Android keep Flutter's.
bool nativeScreensOffered({
  required bool built,
  required bool iOS,
  required bool iPhone,
  required bool iOSAppOnMac,
}) => built && iOS && iPhone && !iOSAppOnMac;

/// Whether [screen] opens natively: where they are [offered], once the
/// person chose it. Flutter's until then.
bool opensNatively(NativeScreenEntry screen, {required bool offered}) =>
    offered &&
    (PreferencesStore.getStringList(PreferenceKeys.nativeScreens)
            ?.contains(screen.id) ??
        false);
