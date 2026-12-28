import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

import '../../../../l10n/app_localizations.dart';
import '../../voice_mode/voice_mode_error_text.dart';

/// Says that a voice call did not start for [error], wherever it was asked for.
void sayVoiceCallNotStarted(BuildContext context, Object error) {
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
