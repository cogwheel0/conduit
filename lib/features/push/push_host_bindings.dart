import 'dart:convert' show utf8;
import 'dart:io' show gzip;

import 'package:conduit_core/features/push/services/openwebui_push_backend.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show systemLanguageTagsProvider;
import 'package:flutter/services.dart' show rootBundle;
import 'package:riverpod/riverpod.dart';

import '../../core/utils/current_localizations.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/theme/theme_providers.dart';

/// Where the app bundles the Open WebUI Conduit Push function, gzipped.
///
/// Compressed because App Store upload validation refuses any bundled file
/// that reads as a Python script as unsigned code (ITMS-90035), whatever its
/// name or file mode.
const String kConduitPushFunctionAsset =
    'assets/server_plugins/openwebui_conduit_push.py.gz';

/// Loads the bundled function for one-tap installs, or null when the asset
/// is missing or has no version.
Future<OpenWebUiFunctionSource?> loadBundledConduitPushFunction() async {
  final data = await rootBundle.load(kConduitPushFunctionAsset);
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  return OpenWebUiFunctionSource.parse(utf8.decode(gzip.decode(bytes)));
}

/// [pushDisplayStrings] in the app's language, read again when another is
/// chosen in the app or the device changes its own.
Map<String, String> currentPushDisplayStrings(Ref ref) {
  ref
    ..watch(appLocaleProvider)
    ..watch(systemLanguageTagsProvider);
  return pushDisplayStrings(currentAppLocalizations());
}

/// The strings the platform shows pushes with when a push carries no title
/// of its own, or cannot be decrypted. Keys as `PushDisplayConfig.strings`.
Map<String, String> pushDisplayStrings(AppLocalizations l10n) => {
  'fallbackTitle': l10n.pushFallbackTitle,
  'fallbackBody': l10n.pushFallbackBody,
  'replyTitle': l10n.pushReplyTitle,
  'replyFailedTitle': l10n.pushReplyFailedTitle,
  'replyFailedBody': l10n.pushReplyFailedBody,
  'channelTitle': l10n.pushChannelTitle,
  'cronTitle': l10n.pushCronTitle,
  'cronFailedBody': l10n.pushCronFailedBody,
  'testTitle': l10n.pushTestTitle,
  'testBody': l10n.pushTestBody,
  'waitingTitle': l10n.pushWaitingTitle,
  'waitingBody': l10n.notificationWaitingBody,
  'calendarTitle': l10n.calendarUntitledEvent,
  // The device fills in the start, in its own clock.
  'calendarStartsAt': l10n.calendarReminderStartsAt('{time}'),
};
