import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../../shared/services/navigation_service.dart';
import '../../chat/widgets/chat_opening_page.dart';
import 'hermes_session_tile.dart';

/// Opens the Hermes chat [sessionId], called [title], on its page
/// ([openChatOnItsPage]). That is there at once, as no Hermes chat is kept on
/// this device.
///
/// One already open is only brought to the front, and read again behind it, as
/// nothing of it has to be waited for.
Future<HermesSessionOpenOutcome> openHermesChatOnItsPage(
  ProviderContainer container, {
  required String sessionId,
  required String title,
  required Future<HermesSessionOpenOutcome> Function({
    bool Function()? stillWanted,
    void Function(Object error)? onFailed,
  })
  open,
  void Function()? onShown,
}) async {
  final shown = container.read(activeConversationProvider)?.id;
  if (shown == 'local:hermes_$sessionId') {
    onShown?.call();
    NavigationService.router.go(Routes.chat);
    return open();
  }
  final opened = await openChatOnItsPage(
    container,
    ChatOpening(kind: ChatOpeningKind.hermes, id: sessionId, title: title),
    atOnce: true,
    onShown: onShown,
    attempt: (attempt) async => switch (await open(
      stillWanted: () => attempt.stillWanted,
      onFailed: attempt.failed,
    )) {
      HermesSessionOpenOutcome.opened => ChatOpenTry.opened,
      HermesSessionOpenOutcome.overtaken => attempt.overtaken(),
      HermesSessionOpenOutcome.failed => ChatOpenTry.failed,
    },
  );
  return switch (opened) {
    ChatOpenTry.opened => HermesSessionOpenOutcome.opened,
    ChatOpenTry.overtaken => HermesSessionOpenOutcome.overtaken,
    ChatOpenTry.failed => HermesSessionOpenOutcome.failed,
  };
}

/// Opens [session] from a list, on its page ([openHermesChatOnItsPage]).
Future<HermesSessionOpenOutcome> openHermesSessionOnItsPage(
  BuildContext context,
  HermesSessionSummary session,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  // The list may be gone by the time the chat is read.
  final app = NavigationService.context ?? context;
  return openHermesChatOnItsPage(
    container,
    sessionId: session.id,
    title: session.title,
    open: ({stillWanted, onFailed}) => openHermesSessionReading(
      app,
      container.read,
      session,
      invalidate: container.invalidate,
      stillWanted: stillWanted,
      onFailed: onFailed,
    ),
  );
}
