import 'dart:async';

import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/tts_voice_utils.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

/// The row whose options are the voices ([buildNativeAudioSheetParts]).
const voicePickerId = 'tts-voice-picker';

String? _voiceOf(NativeSheetOptionConfig option) =>
    option.id == ttsSystemDefaultVoiceId ? null : option.id;

/// The end of a row in the voice list: says a sentence in that voice, which
/// does not choose it, and stops it.
class VoiceSampleButton extends ConsumerWidget {
  const VoiceSampleButton({super.key, required this.option});

  final NativeSheetOptionConfig option;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final voice = _voiceOf(option);
    final playing = ref.watch(
      voiceSampleProvider.select(
        (sample) => sample != null && sample.playing && sample.voiceId == voice,
      ),
    );
    return ConduitIconButton(
      key: ValueKey<String>('voice-sample-${option.id}'),
      icon: playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
      tooltip: playing ? l10n.ttsStop : l10n.ttsPlaySample(option.label),
      onPressed: () => unawaited(
        ref
            .read(textToSpeechControllerProvider.notifier)
            .toggleVoiceSample(voiceId: voice, text: l10n.ttsPreviewText),
      ),
    );
  }
}

/// Over the voice list while it is open: says when a voice could not be
/// played, and ends the sample as the list closes or a call begins.
class VoiceSampleNotice extends ConsumerStatefulWidget {
  const VoiceSampleNotice({super.key});

  @override
  ConsumerState<VoiceSampleNotice> createState() => _VoiceSampleNoticeState();
}

class _VoiceSampleNoticeState extends ConsumerState<VoiceSampleNotice> {
  late final TextToSpeechController _speech;
  bool _followsRoute = false;

  void _stop() => unawaited(_speech.stopVoiceSample());

  @override
  void initState() {
    super.initState();
    _speech = ref.read(textToSpeechControllerProvider.notifier);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_followsRoute) return;
    _followsRoute = true;
    // As it is closed, not once it has slid away.
    unawaited(ModalRoute.of(context)?.popped.then((_) => _stop()));
  }

  @override
  void dispose() {
    // Taken away without being closed. Later, as the tree is locked now.
    scheduleMicrotask(_stop);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      chatVoiceModeControllerProvider.select((call) => call.isActive),
      (_, active) {
        if (active) _stop();
      },
    );
    final failed = ref.watch(
      voiceSampleProvider.select((sample) => sample?.failed ?? false),
    );
    if (!failed) return const SizedBox.shrink();
    final theme = context.conduitTheme;
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: Semantics(
        liveRegion: true,
        child: Text(
          AppLocalizations.of(context)!.ttsSampleFailed,
          key: const ValueKey<String>('voice-sample-failed'),
          style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
        ),
      ),
    );
  }
}
