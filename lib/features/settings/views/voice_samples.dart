import 'dart:async';

import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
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
  const VoiceSampleButton({
    super.key,
    required this.option,
    required this.list,
  });

  final NativeSheetOptionConfig option;

  /// The open list, as its [VoiceSampleNotice] has it.
  final Object list;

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
      onPressed: ref.watch(voiceSamplesAllowedProvider)
          ? () => unawaited(
              ref
                  .read(textToSpeechControllerProvider.notifier)
                  .toggleVoiceSample(
                    voiceId: voice,
                    text: l10n.ttsPreviewText,
                    list: list,
                  ),
            )
          : null,
    );
  }
}

/// Over the voice list while it is open: says when a voice could not be
/// played, and ends the sample as the list closes or a call begins.
class VoiceSampleNotice extends ConsumerStatefulWidget {
  const VoiceSampleNotice({super.key, required this.list});

  /// Names this opening of the list: it ends only the samples it asked for.
  final Object list;

  @override
  ConsumerState<VoiceSampleNotice> createState() => _VoiceSampleNoticeState();
}

class _VoiceSampleNoticeState extends ConsumerState<VoiceSampleNotice> {
  late final TextToSpeechController _speech;
  bool _followsRoute = false;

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
    final list = widget.list;
    unawaited(
      ModalRoute.of(context)?.popped.then((_) => _speech.stopVoiceSample(list)),
    );
  }

  @override
  void dispose() {
    // Taken away without being closed. Later, as the tree is locked now.
    final list = widget.list;
    scheduleMicrotask(() => unawaited(_speech.stopVoiceSample(list)));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(voiceSamplesAllowedProvider, (_, allowed) {
      if (!allowed) unawaited(_speech.stopVoiceSample(widget.list));
    });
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
