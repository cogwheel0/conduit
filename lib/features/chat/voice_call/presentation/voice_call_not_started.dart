import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

import '../../../../l10n/app_localizations.dart';
import '../../voice_mode/voice_mode_error_text.dart';
import 'voice_call_launcher.dart';

/// Says that a voice call did not start for [error], wherever it was asked for,
/// unless the app has said so ([VoiceCallStartException.chatCovered]).
void sayVoiceCallNotStarted(BuildContext context, Object error) {
  if (error is VoiceCallStartException && error.chatCovered) return;
  final failure = voiceCallFailure(
    AppLocalizations.of(context) ?? currentAppLocalizations(),
    error,
  );
  AdaptiveSnackBar.show(
    context,
    message: failure.text,
    maxLines: failure.foreign ? AdaptiveSnackBar.foreignWordLines : null,
    type: AdaptiveSnackBarType.error,
  );
}
