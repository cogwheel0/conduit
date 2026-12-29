import 'dart:async';

import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart'
    show TemporaryChatNeedsConnectionException;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import 'chat_backend_not_ready_notice.dart';
import 'temporary_chat_refused_notice.dart';
import 'use_https_button.dart';

/// Runs [turn] and, where it would take what was said in a temporary chat to a
/// server that has not had it ([EarlierMessagesNotSent]), asks first: after a
/// yes [turn] runs again with it, and takes the chat along as its own last
/// step. Returns whether it ran; after a no it did not, and nothing changed. An
/// account that may not have the chat is not asked about, but told so
/// ([TemporaryChatCannotGoOnException]), and it did not run either. What else
/// refuses it is thrown as it is.
///
/// Where [context]'s own notices would be hidden, [tell] says them, and answers
/// whether it did; [offerHttps], given with it, says that the server takes
/// messages only at its https address, with the way there. [onAsk] runs before
/// the question shows.
///
/// Through [container], which outlives the widget that asks: the page is drawn
/// again under the chat's new id.
Future<bool> runAskingForEarlierMessages(
  BuildContext context,
  ProviderContainer container,
  Future<void> Function(EarlierMessagesYes? agreed) turn, {
  void Function()? onAsk,
  bool Function(String message)? tell,
  bool Function()? offerHttps,
  // The message is on its way while its question is open.
}) => onItsWay(container, () async {
  EarlierMessagesYes? agreed;
  while (true) {
    try {
      await turn(agreed);
      return true;
    } on EarlierMessagesNotSent catch (refusal) {
      onAsk?.call();
      if (!context.mounted) return false;
      agreed = await _yesTo(
        context,
        container,
        refusal.earlier,
        tell,
        offerHttps,
      );
      if (agreed == null) return false;
    } on TemporaryChatCannotGoOnException catch (refusal) {
      if (!context.mounted) return false;
      final words = AppLocalizations.of(context)!.temporaryChatCannotGoOn;
      if (!(tell?.call(words) ?? false)) {
        showTemporaryChatRefused(context, refusal);
      }
      return false;
    }
  }
});

Future<EarlierMessagesYes?> _yesTo(
  BuildContext context,
  ProviderContainer container,
  EarlierMessages earlier,
  bool Function(String message)? tell,
  bool Function()? offerHttps,
) async {
  final l10n = AppLocalizations.of(context)!;
  if (!await ThemedDialogs.confirm(
    context,
    title: earlier.goAlong
        ? l10n.earlierMessagesTitle(_serverOf(earlier))
        : l10n.hermesKeepsTitle(_serverOf(earlier)),
    message: earlierMessagesQuestion(
      l10n,
      earlier,
      staysTemporary: !container.read(temporaryChatEnforcedProvider),
    ),
    confirmText: l10n.send,
  )) {
    return null;
  }
  final yes = EarlierMessagesYes(earlier);
  try {
    // Its waits here, where what they meet can be said.
    await readyToTakeEarlierMessages(container, yes);
    return yes;
  } on ChatBackendNotReadyException catch (error) {
    if (!context.mounted) return null;
    if (!(tell?.call(chatBackendNotReadyMessage(l10n, error.reason)) ??
        false)) {
      showChatBackendNotReady(context, error.reason);
    }
  } catch (error, stackTrace) {
    DebugLogger.error(
      'earlier-messages-not-ready',
      scope: 'chat/temporary',
      error: error.runtimeType,
      stackTrace: stackTrace,
    );
    final forHttps =
        error is TemporaryChatNeedsConnectionException && error.httpsOnly;
    final words = forHttps ? l10n.serverTakesHttpsOnly : l10n.errorMessage;
    final offers =
        forHttps &&
        httpsCanHelp(container.read(activeServerProvider).asData?.value);
    if (context.mounted &&
        !(offers && (offerHttps?.call() ?? false)) &&
        !(tell?.call(words) ?? false)) {
      // The page's own: the bar can outlast what asked.
      final page = Navigator.of(context, rootNavigator: true).context;
      AdaptiveSnackBar.show(
        context,
        message: offers ? l10n.queuedNeedsHttps : words,
        type: AdaptiveSnackBarType.error,
        action: offers ? l10n.serverHttpsOfferAccept : null,
        onActionPressed: offers
            ? () {
                if (page.mounted) unawaited(useHttps(page, container));
              }
            : null,
      );
    }
  }
  return null;
}

String _serverOf(EarlierMessages earlier) => switch (earlier.serverHost) {
  final host? => '${earlier.server} ($host)',
  null => earlier.server,
};

/// Which model the turn is on, and that the chat's messages go to its server;
/// where none do, what Hermes keeps.
String earlierMessagesGoTo(AppLocalizations l10n, EarlierMessages earlier) =>
    earlier.goAlong
    ? l10n.earlierMessagesMessage(earlier.model, _serverOf(earlier))
    : l10n.hermesKeepsMessage;

/// What the question says under its title. [staysTemporary]: said unless the
/// account's chats all are.
String earlierMessagesQuestion(
  AppLocalizations l10n,
  EarlierMessages earlier, {
  required bool staysTemporary,
}) => [
  earlierMessagesGoTo(l10n, earlier),
  if (staysTemporary && earlier.goAlong) l10n.earlierMessagesStaysTemporary,
  if (earlier.hasDocuments) l10n.earlierMessagesDocuments,
  if (earlier.sendsDocuments) l10n.earlierMessagesDocumentsSent,
  if (earlier.hermesKeeps && earlier.goAlong) l10n.hermesKeepsMessage,
].join(' ');
