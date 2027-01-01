import 'dart:async';

import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'not_sent_notice.dart';

/// Why a turn was not sent, for [reason].
String chatBackendNotReadyMessage(
  AppLocalizations l10n,
  ChatBackendNotReady reason,
) => switch (reason) {
  ChatBackendNotReady.openWebUiSignedOut => l10n.chatBackendSignInRequired(
    'Open WebUI',
  ),
  ChatBackendNotReady.libreChatSignedOut => l10n.chatBackendSignInRequired(
    l10n.libreChatTitle,
  ),
  ChatBackendNotReady.hermesAwaitsSignIn => l10n.chatBackendSignInRequired(
    'Hermes',
  ),
  ChatBackendNotReady.hermesNotConfigured => l10n.chatBackendHermesNotSetUp,
  ChatBackendNotReady.hermesTurnedOff => l10n.chatBackendHermesTurnedOff,
  ChatBackendNotReady.modelUnavailable => l10n.chatBackendModelUnavailable,
  ChatBackendNotReady.tailscaleNotConnected => l10n.tailscaleAlwaysNotConnected,
  ChatBackendNotReady.tailscaleNotInBuild => l10n.tailscaleAlwaysNotInBuild,
  ChatBackendNotReady.tailscaleNoRoute => l10n.tailscaleAlwaysNoRoute,
  ChatBackendNotReady.tailscaleNotAllowed => l10n.tailscaleNotAllowed,
  ChatBackendNotReady.savedServersUnread => l10n.savedServersUnread,
  ChatBackendNotReady.directChatOtherModel =>
    l10n.chatStaysOnDeviceNeedsDirectModel,
  ChatBackendNotReady.modelCannotAnswer => l10n.chatModelCannotAnswer,
  ChatBackendNotReady.modelsUnread => l10n.unableToLoadModels,
};

/// Says a message was not sent because the context attached to it (notes,
/// knowledge, web pages) is not taken by the model it goes to
/// ([ChatContextNotTakenException]); the draft and its context stay.
void showChatContextNotTaken(BuildContext context) {
  AdaptiveSnackBar.show(
    context,
    message: AppLocalizations.of(context)!.chatContextNotTaken,
    type: AdaptiveSnackBarType.error,
    whileMeant: whileChatShown(context),
  );
}

/// Says a message was not sent because no model is chosen, or the server's
/// could not be read ([unread]); the draft stays.
void showNoModelToSendWith(BuildContext context, {required bool unread}) {
  final l10n = AppLocalizations.of(context)!;
  final models = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(modelsProvider);
  AdaptiveSnackBar.show(
    context,
    message: unread
        ? l10n.unableToLoadModels
        : models.hasError
        ? l10n.failedToLoadModels
        : models.value?.isNotEmpty ?? false
        ? l10n.noModelSelected
        : l10n.noModelsAvailable,
    type: AdaptiveSnackBarType.error,
    whileMeant: whileChatShown(context),
  );
}

/// Says why a send, regenerate or edit was refused before anything was
/// written. A Hermes gateway waiting for its sign-in is offered it here, as
/// the error card on a failed answer offered it; the draft is still there to
/// send once it is done.
void showChatBackendNotReady(BuildContext context, ChatBackendNotReady reason) {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  final gateway = reason == ChatBackendNotReady.hermesAwaitsSignIn
      ? container.read(hermesApiServiceProvider)
      : null;
  final signIn = gateway is HermesDesktopApiService ? gateway : null;
  AdaptiveSnackBar.show(
    context,
    message: chatBackendNotReadyMessage(l10n, reason),
    type: AdaptiveSnackBarType.error,
    whileMeant: whileChatShown(context),
    action: signIn == null ? null : l10n.signIn,
    onActionPressed: signIn == null
        ? null
        : () => unawaited(
            signIn.signInNative().then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                DebugLogger.error(
                  'gateway-sign-in-failed',
                  scope: 'chat/backend-not-ready',
                  error: error,
                  stackTrace: stackTrace,
                );
                // As the error card's own Sign In Again says it.
                if (!context.mounted) return;
                AdaptiveSnackBar.show(
                  context,
                  message: l10n.hermesErrorActionFailed,
                  type: AdaptiveSnackBarType.error,
                );
              },
            ),
          ),
  );
}
