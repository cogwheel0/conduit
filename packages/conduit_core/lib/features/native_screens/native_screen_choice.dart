import 'package:riverpod/riverpod.dart';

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

/// The sidebar's archived chats, which open natively as a screen of their
/// own and otherwise expand under the Chats list.
const NativeScreenEntry archivedChatsScreen = NativeScreenEntry(
  'archived_chats',
);

/// The sidebar's chat list, which shows natively in a drawer of its own
/// on an iPhone, and otherwise in Flutter's sidebar.
const NativeScreenEntry chatListScreen = NativeScreenEntry('chat_list');

/// The chat page, which shows natively over the app on an iPhone where the
/// chat list is native too, and otherwise as Flutter's page.
const NativeScreenEntry chatPageScreen = NativeScreenEntry('chat_page');

/// The screens that may be native.
const List<NativeScreenEntry> nativeScreenEntries = [
  archivedChatsScreen,
  chatListScreen,
  chatPageScreen,
];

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

/// Whether native screens are offered on this device
/// ([nativeScreensOffered], which a build without them answers false). The
/// host answers it; a host without native screens leaves it false.
final nativeScreensOfferedProvider = FutureProvider<bool>((ref) async => false);

/// The ids of the screens the person chose native, as stored in
/// [PreferenceKeys.nativeScreens], device-wide.
final nativeScreenChoicesProvider =
    NotifierProvider<NativeScreenChoices, Set<String>>(NativeScreenChoices.new);

final class NativeScreenChoices extends Notifier<Set<String>> {
  @override
  Set<String> build() => {
    ...?PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
  };

  /// Chooses [screen] native, or Flutter's again. Ids this build does not
  /// know are kept, for a build that does.
  Future<void> choose(NativeScreenEntry screen, {required bool native}) async {
    final stored = <String>[
      ...?PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
    ]..remove(screen.id);
    if (native) stored.add(screen.id);
    state = stored.toSet();
    await PreferencesStore.put(PreferenceKeys.nativeScreens, stored);
  }
}

/// Whether [screen] opens natively now ([opensNatively]). Asks the host
/// whether native screens are offered only once the person chose one, so a
/// launch with every screen Flutter's never asks.
final nativeScreenChosenProvider = Provider.family<bool, NativeScreenEntry>((
  ref,
  screen,
) {
  if (!ref.watch(nativeScreenChoicesProvider).contains(screen.id)) {
    return false;
  }
  return ref.watch(nativeScreensOfferedProvider).value ?? false;
});
