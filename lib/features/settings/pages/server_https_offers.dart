import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../settings_pages.dart';

/// The https address offered for each http one of [server] that has one, by
/// the address's id.
Future<Map<String, String>> httpsAddressesOf(
  ProviderContainer container,
  OpenWebUiServer server,
) async {
  // Side by side: one out of reach keeps the others waiting else.
  final offered = await Future.wait([
    for (final endpoint in server.endpoints)
      httpsAddressToOffer(
        container,
        ServerAddressDraft.of(endpoint).configAt(endpoint.url),
        serverId: server.id,
        endpointId: endpoint.id,
      ),
  ]);
  return {
    for (final (index, endpoint) in server.endpoints.indexed)
      endpoint.id: ?offered[index],
  };
}

/// Offers the https address of the http one [draft] has, and puts
/// it there when chosen. Asked before the address is checked: the check takes
/// the redirect there for a sign-in proxy. False when the question was left
/// without an answer, which is none for http either.
Future<bool> askForHttps(
  ProviderContainer container,
  SettingsSurface surface,
  AppLocalizations l10n, {
  required String serverId,
  required String? endpointId,
  required ServerAddressDraft draft,
  required bool Function() stillOpen,
}) async {
  if (validateServerAddressInput(draft.url) != null) return true;
  final address = await httpsAddressToOffer(
    container,
    draft.configAt(formatServerAddressInput(draft.url, saved: draft.from?.url)),
    serverId: serverId,
    endpointId: endpointId,
    typedScheme: hasExplicitHttpScheme(draft.url),
  );
  if (address == null || !stillOpen()) return true;
  final answer = await surface.ask(
    title: l10n.serverHttpsOfferTitle,
    message: l10n.serverHttpsOfferMessage(address),
    actions: [
      NativeSheetAlertAction(
        'http',
        l10n.serverHttpsOfferDecline,
        style: NativeSheetAlertStyle.cancel,
      ),
      NativeSheetAlertAction('https', l10n.serverHttpsOfferAccept),
    ],
  );
  if (answer == 'https') draft.url = address;
  return answer != null;
}
