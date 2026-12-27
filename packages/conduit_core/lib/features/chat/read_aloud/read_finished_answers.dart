import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:riverpod/riverpod.dart';

/// This device's Auto-Playback Response, for chats that are not an Open WebUI
/// account's.
final readFinishedAnswersHereProvider =
    NotifierProvider<ReadFinishedAnswersHere, bool>(
      ReadFinishedAnswersHere.new,
    );

class ReadFinishedAnswersHere extends Notifier<bool> {
  @override
  bool build() =>
      PreferencesStore.getBool(PreferenceKeys.readFinishedAnswers) ?? false;

  Future<void> set(bool on) async {
    await PreferencesStore.putOrKeep(PreferenceKeys.readFinishedAnswers, on);
    if (ref.mounted) state = on;
  }
}

final readFinishedAnswersSwitchProvider = Provider<AccountOrDeviceSwitch>(
  (ref) => accountOrDeviceSwitch(
    ref,
    InterfaceSwitch.responseAutoPlayback,
    onDevice: () => ref.watch(readFinishedAnswersHereProvider),
  ),
);

/// Whether the open chat's answers are read aloud as they are finished. Off
/// while the account's setting isn't known.
final readFinishedAnswersProvider = NotifierProvider<ReadFinishedAnswers, bool>(
  ReadFinishedAnswers.new,
);

class ReadFinishedAnswers extends AccountOrDeviceSetting {
  @override
  InterfaceSwitch get inAccount => InterfaceSwitch.responseAutoPlayback;

  @override
  Provider<AccountOrDeviceSwitch> get shown =>
      readFinishedAnswersSwitchProvider;

  @override
  Future<void> setOnDevice(bool on) =>
      ref.read(readFinishedAnswersHereProvider.notifier).set(on);
}
