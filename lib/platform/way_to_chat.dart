import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/platform/uncover_app.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

typedef FrontRead = T Function<T>(ProviderListenable<T> provider);

/// Takes away what [clearWayToChat] said last, if it still shows.
VoidCallback? _takeBack;

/// Closes what lies over the chat and holds nothing of the user's, so what
/// opens there next is seen. Returns false, with nothing lost, when something
/// has to stay; with [tell] the app says so.
Future<bool> clearWayToChat({bool tell = true}) async {
  if (!await uncoverApp(
    tell: tell ? currentAppLocalizations().closeWhatIsOpenFirst : null,
  )) {
    return false;
  }
  if (NavigationService.closeOverChat()) {
    // It is not true any more.
    _takeBack?.call();
    _takeBack = null;
    return true;
  }
  if (tell) sayWhatIsOpen();
  return false;
}

/// Says over the app's own pages that something has to be closed first.
void sayWhatIsOpen() {
  final context = NavigationService.contextOnTop;
  if (context == null || !context.mounted) return;
  _takeBack?.call();
  _takeBack = AdaptiveSnackBar.show(
    context,
    message: currentAppLocalizations().closeWhatIsOpenFirst,
    type: AdaptiveSnackBarType.warning,
  );
}

/// Completes once [clearWayToChat] finds the way clear, saying once that
/// something is in it. Null when it is clear now, so nothing the user does
/// next comes first; iOS has to be asked. It looks again rather than listens:
/// what is in the way can be a Flutter page, a form's text or an iOS sheet.
Future<void>? untilWayToChat() =>
    defaultTargetPlatform != TargetPlatform.iOS &&
        NavigationService.closeOverChat()
    ? null
    : _untilWayToChat();

/// The one that looks again, however many wait.
Future<void>? _looking;

Future<void> _untilWayToChat() async {
  if (await clearWayToChat()) return;
  await (_looking ??= _look().whenComplete(() => _looking = null));
}

Future<void> _look() async {
  do {
    await _aMoment();
  } while (!await clearWayToChat(tell: false));
}

Future<void> _aMoment() =>
    Future<void>.delayed(const Duration(milliseconds: 300));

/// What the user has chosen to see: it changes when another chat or New Chat
/// is chosen, whichever backend's, and not when the open chat takes its
/// server's id.
Object chosenChat(FrontRead read) => (
  read(conversationSelectionProvider).generation,
  read(hermesSessionNavigationEpochProvider),
);

/// Asks for the front, for what cannot be told that it waits ([comesUp]).
FrontRequest askForFront(FrontRead read) =>
    read(frontRequestsProvider).ask(() => chosenChat(read));

/// Whether something asked for later, or a chat the user opened since, takes
/// the place of [request]. A sign-in puts chats away, and opens none.
bool gaveWay(FrontRead read, FrontRequest request) =>
    !request.isNewest ||
    !request.stands &&
        (read(conversationSelectionProvider).isLoading ||
            read(activeConversationProvider) != null);

/// Waits for the way to the chat, and for what was shared before. Returns
/// whether [request] is still wanted then. From here every choice counts, New
/// Chat too: what it may have waited for before, a sign-in, is over.
Future<bool> comesUp(FrontRead read, FrontRequest request) async {
  if (gaveWay(read, request)) return false;
  request.choiceCountsFromHere();
  await untilFrontIsFree(read(frontRequestsProvider));
  return request.stands;
}

/// [untilWayToChat], and until what was shared before is in its chat.
Future<void>? untilFrontIsFree(FrontRequests requests) {
  final way = untilWayToChat();
  return way == null && !requests.sharesComing ? null : _until(way, requests);
}

Future<void> _until(Future<void>? way, FrontRequests requests) async {
  await way;
  // A share that has to be tried again and again, or that copies a large file,
  // does not hold it for ever: a tap that seems to do nothing is worse than a
  // share that comes up over what was tapped.
  for (var moments = 0; requests.sharesComing && moments < 10; moments++) {
    await _aMoment();
    await untilWayToChat();
  }
}
