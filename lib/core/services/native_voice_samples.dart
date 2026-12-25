import 'dart:async';

import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:riverpod/riverpod.dart';

import '../utils/current_localizations.dart';
import '../utils/tts_voice_utils.dart';
import 'native_sheet_bridge.dart';

/// The play buttons of the iPhone's native voice list. The list says when it
/// is on screen and which button was tapped; the core plays, and says what the
/// buttons show. As `VoiceSampleButton` and `VoiceSampleNotice` do for the list
/// Flutter draws.
class NativeVoiceSamples {
  NativeVoiceSamples(this._container);

  static const _picker = 'tts-voice-picker';

  final ProviderContainer _container;

  /// This opening of the list, or null: it ends only the samples it asked for.
  Object? _list;
  late TextToSpeechController _speech;
  final _following = <ProviderSubscription<Object?>>[];

  void handle(NativeSheetEvent event) {
    switch (event) {
      case NativeSheetControlChanged(id: '$_picker-samples', :final value):
        value == true ? _open() : close();
      case NativeSheetControlChanged(
        id: '$_picker-sample',
        value: final String option,
      ):
        final list = _list;
        if (list == null) return;
        unawaited(
          _speech.toggleVoiceSample(
            voiceId: option == ttsSystemDefaultVoiceId ? null : option,
            text: currentAppLocalizations().ttsPreviewText,
            list: list,
          ),
        );
      case NativeSheetDismissed():
        close();
      default:
        break;
    }
  }

  void _open() {
    close();
    final list = _list = Object();
    _speech = _container.read(textToSpeechControllerProvider.notifier);
    _following
      ..add(_container.listen(voiceSampleProvider, (_, _) => _show()))
      ..add(
        _container.listen<bool>(voiceSamplesAllowedProvider, (_, allowed) {
          if (!allowed) unawaited(_speech.stopVoiceSample(list));
          _show();
        }),
      );
    _show();
  }

  /// The list is gone, and its sample with it.
  void close() {
    final list = _list;
    if (list == null) return;
    _list = null;
    for (final subscription in _following) {
      subscription.close();
    }
    _following.clear();
    unawaited(_speech.stopVoiceSample(list));
  }

  void _show() {
    final l10n = currentAppLocalizations();
    final sample = _container.read(voiceSampleProvider);
    unawaited(
      NativeSheetBridge.instance.updateOptionSamples(
        _picker,
        playingId: sample != null && sample.playing
            ? sample.voiceId ?? ttsSystemDefaultVoiceId
            : null,
        enabled: _container.read(voiceSamplesAllowedProvider),
        stopLabel: l10n.ttsStop,
        notice: sample != null && sample.failed ? l10n.ttsSampleFailed : null,
      ),
    );
  }
}
