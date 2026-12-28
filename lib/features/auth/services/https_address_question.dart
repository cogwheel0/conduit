import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show addressChangeReplyGuardProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../profile/widgets/account_actions.dart'
    show confirmChangingAddressInUse;

/// [address], [typed] with http, at its https address when the user chose
/// that. Asked before the address is checked: the check takes the redirect
/// there for a sign-in proxy. Not asked where [typed] is null: the page that
/// handed the address over did. Null when the question was left without an
/// answer, which is none for http either.
///
/// Where an account is added, one [serverId] doesn't name, the saved server
/// that has the http address moves too: the account would join a second one.
/// Throws why it couldn't.
Future<ServerConfig?> atHttpsIfChosen(
  BuildContext context,
  String? typed,
  ServerConfig address, {
  String? serverId,
  String? endpointId,
}) async {
  if (typed == null || !Uri.parse(address.url).isScheme('http')) return address;
  final container = ProviderScope.containerOf(context, listen: false);
  // Read before the server is asked. That it can't be is said only if it is
  // needed: most addresses connected to move nothing.
  final move = serverId == null
      ? beginHttpsMove(container, server: address, joining: true)
      : null;
  move?.ignore();
  final offered = await httpsAddressToOffer(
    container,
    address,
    serverId: serverId,
    endpointId: endpointId,
    typedScheme: hasExplicitHttpScheme(typed),
  );
  if (offered == null || !context.mounted) return address;
  final agreed = await offerHttps(context, offered);
  if (agreed != true) return agreed == null ? null : address;
  if (move != null) {
    if (!context.mounted) return null;
    try {
      switch (await moveToHttps(
        context,
        container,
        server: address,
        to: offered,
        joining: true,
        begun: move,
      )) {
        case ServerAddressProblemFailure(:final problem, :final savedAs):
          throw ServerAddressInputException(problem, savedAs: savedAs);
        case ServerAddressErrorText(:final text):
          throw Exception(text);
        case null:
      }
    } on HttpsMoveDeclined {
      return null;
    }
  }
  return atHttps(address, offered);
}

/// Asks whether to go on at [address], a server's https one. Null when the
/// question was left without an answer.
Future<bool?> offerHttps(BuildContext context, String address) async {
  final l10n = AppLocalizations.of(context)!;
  bool? agreed;
  await AdaptiveAlertDialog.show(
    context: context,
    title: l10n.serverHttpsOfferTitle,
    message: l10n.serverHttpsOfferMessage(address),
    actions: [
      AlertAction(
        title: l10n.serverHttpsOfferDecline,
        style: AlertActionStyle.cancel,
        onPressed: () => agreed = false,
      ),
      AlertAction(
        title: l10n.serverHttpsOfferAccept,
        onPressed: () => agreed = true,
      ),
    ],
  );
  return agreed;
}

/// [server] at [address], its https one.
ServerConfig atHttps(ServerConfig server, String address) => server.copyWith(
  url: address,
  // A proxy's cookie was issued to the http address.
  customHeaders: {
    for (final entry in server.customHeaders.entries)
      if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
  },
);

/// [moveSavedAddressToHttps], its questions asked over [context]. It begins here,
/// or with [begun] where something was asked before.
Future<ServerAddressFailure?> moveToHttps(
  BuildContext context,
  ProviderContainer container, {
  required ServerConfig server,
  required String to,
  required bool joining,
  Future<HttpsMove>? begun,
}) async => moveSavedAddressToHttps(
  container,
  await (begun ??
      beginHttpsMove(container, server: server, joining: joining)),
  to: to,
  confirmSendingSession: (address) async {
    if (!context.mounted) return false;
    final l10n = AppLocalizations.of(context)!;
    return ThemedDialogs.confirm(
      context,
      title: l10n.accountsAddressConfirmTitle,
      message: l10n.accountsAddressConfirmMessage(address.authority),
      confirmText: l10n.accountsAddressConfirmAction,
    );
  },
  confirmChangingInUse: () async =>
      context.mounted && await confirmChangingAddressInUse(context, container),
  replyArrives: container.read(addressChangeReplyGuardProvider),
  stillWanted: () => context.mounted,
);
