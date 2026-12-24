import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/themed_dialogs.dart';

/// [address], [typed] with http, at its https address when the user chose
/// that. Asked before the address is checked: the check takes the redirect
/// there for a sign-in proxy. Not asked where [typed] is null: the page that
/// handed the address over did.
Future<ServerConfig> atHttpsIfChosen(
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
  final agreed = await ThemedDialogs.confirm(
    context,
    title: l10n.serverHttpsOfferTitle,
    message: l10n.serverHttpsOfferMessage(offered),
    confirmText: l10n.serverHttpsOfferAccept,
    cancelText: l10n.serverHttpsOfferDecline,
    barrierDismissible: false,
  );
  if (!agreed) return address;
  // A proxy's cookie was issued to the http address.
  return address.copyWith(
    url: offered,
    customHeaders: {
      for (final entry in address.customHeaders.entries)
        if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
    },
  );
}
