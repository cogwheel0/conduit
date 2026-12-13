import 'package:conduit_core/services/settings_service.dart' show SttPreference;

/// Capabilities of the phone's speech plugins. A different host can supply
/// its own recognizer and speech engine through the voice ports.
enum PhoneVoiceHost {
  ios,
  android,
  other;

  static PhoneVoiceHost forSystem(String operatingSystem) =>
      switch (operatingSystem) {
        'ios' => ios,
        'android' => android,
        _ => other,
      };

  bool get supportsSpeech => this != other;
  bool get automaticLanguage => this == android;

  /// iOS holds capture across assistant turns to keep the call alive while
  /// locked. Android's foreground service lets it release the microphone.
  bool get holdCaptureBetweenTurns => this == ios;

  bool callKitRegionAllowed(String? country) =>
      this != ios || country?.toUpperCase() != 'CN';
}

enum DictationRoute { device, server, unavailable }

/// A server preference falls back to device recognition when the current
/// chat cannot transcribe. Device-only speech never falls back to a server.
DictationRoute dictationRoute({
  required SttPreference preference,
  required bool serverAvailable,
  required bool deviceAvailable,
}) {
  if (preference == SttPreference.serverOnly && serverAvailable) {
    return DictationRoute.server;
  }
  return deviceAvailable ? DictationRoute.device : DictationRoute.unavailable;
}

bool shouldSettleNativeDictation({
  required bool isFinal,
  required bool nativeAccumulateResults,
  required bool usingServerStt,
}) => isFinal && nativeAccumulateResults && !usingServerStt;
