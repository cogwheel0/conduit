import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// Something that failed and may fail again, said with a Retry: the last time
/// only. With a screen reader Android keeps such a notice until it is
/// dismissed, and would queue the next one behind it.
final class RetryNotice {
  VoidCallback? _close;

  void show(
    BuildContext context,
    String message, {
    required VoidCallback onRetry,
  }) {
    close();
    _close = AdaptiveSnackBar.show(
      context,
      message: message,
      type: AdaptiveSnackBarType.error,
      action: AppLocalizations.of(context)!.retry,
      onActionPressed: onRetry,
      whileMeant: () => context.mounted,
    );
  }

  /// Takes the notice away, and no other: later, as what ends it can tell
  /// while widgets build.
  void close() {
    if (_close case final close?) scheduleMicrotask(close);
    _close = null;
  }
}
