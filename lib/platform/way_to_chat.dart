import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart';

import 'conduit_platform_apis.g.dart';

/// Closes what lies over the chat and holds nothing of the user's, so what
/// opens there next is seen. Returns false, with nothing lost, when something
/// has to stay; with [tell] the app says so.
Future<bool> clearWayToChat({bool tell = true}) async {
  final message = currentAppLocalizations().closeWhatIsOpenFirst;
  if (await _sheetHoldsUnsaved(tell ? message : null)) return false;
  if (NavigationService.closeOverChat()) return true;
  final context = NavigationService.context;
  if (tell && context != null && context.mounted) {
    AdaptiveSnackBar.show(
      context,
      message: message,
      type: AdaptiveSnackBarType.warning,
    );
  }
  return false;
}

/// Whether the iOS sheet that is open holds something unsaved. Shows [tell]
/// over it when it does.
Future<bool> _sheetHoldsUnsaved(String? tell) async {
  if (!NativeSheetBridge.instance.mayHoldUnsaved) return false;
  try {
    return await NativeSheetHostApi().holdsUnsaved(tell);
  } on PlatformException catch (error) {
    DebugLogger.log(
      'Unable to ask the open sheet: ${error.code}',
      scope: 'platform/way-to-chat',
    );
    return false;
  }
}

/// Completes once [clearWayToChat] finds the way clear, saying once that
/// something is in it. Null when it is clear now, so nothing the user does
/// next comes first. It looks again rather than listens: what is in the way can
/// be a Flutter page, a form's text or an iOS sheet.
Future<void>? untilWayToChat() =>
    !NativeSheetBridge.instance.mayHoldUnsaved &&
        NavigationService.closeOverChat()
    ? null
    : _untilWayToChat();

Future<void> _untilWayToChat() async {
  for (var tell = true; !await clearWayToChat(tell: tell); tell = false) {
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
}

int _asked = 0;

/// Waits as [untilWayToChat] does, for what is asked for from outside and
/// cannot be told that it waits, such as a widget. Returns whether to go on:
/// only the last one asked for comes up.
Future<bool> lastOnWayToChat() async {
  final asked = ++_asked;
  if (untilWayToChat() case final wait?) await wait;
  return asked == _asked;
}
