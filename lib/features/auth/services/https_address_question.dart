import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// [address], [typed] with http, at its https address when the user chose
/// that. Asked before the address is checked: the check takes the redirect
/// there for a sign-in proxy. Not asked where [typed] is null: the page that
/// handed the address over did. Null when the question was left without an
/// answer, which is none for http either.
Future<ServerConfig?> atHttpsIfChosen(
  BuildContext context,
  String? typed,
  ServerConfig address, {
  String? serverId,
  String? endpointId,
}) async {
  if (typed == null || !hasExplicitHttpScheme(typed)) return address;
  final offered = await httpsAddressToOffer(
    ProviderScope.containerOf(context, listen: false),
    address,
    serverId: serverId,
    endpointId: endpointId,
  );
  if (offered == null || !context.mounted) return address;
  final l10n = AppLocalizations.of(context)!;
  bool? agreed;
  await AdaptiveAlertDialog.show(
    context: context,
    title: l10n.serverHttpsOfferTitle,
    message: l10n.serverHttpsOfferMessage(offered),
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
  if (agreed != true) return agreed == null ? null : address;
  // A proxy's cookie was issued to the http address.
  return address.copyWith(
    url: offered,
    customHeaders: {
      for (final entry in address.customHeaders.entries)
        if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
    },
  );
}
