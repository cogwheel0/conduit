import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_names.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// What the account list calls [entry]: its user's name, else their email,
/// else the server it is on.
String accountDisplayName(OpenWebUiAccountEntry entry, AppLocalizations l10n) {
  final name = entry.summary.name?.trim();
  if (name != null && name.isNotEmpty) return name;
  final email = entry.summary.email?.trim();
  if (email != null && email.isNotEmpty) return email;
  final server = entry.serverName;
  return server.isNotEmpty ? server : l10n.userFallbackName;
}

/// The line under an account: who it is and where, or that it needs a
/// sign-in.
String accountDetailLine(OpenWebUiAccountEntry entry, AppLocalizations l10n) {
  final email = entry.summary.email?.trim();
  return [
    if (!entry.hasSession)
      l10n.accountsSignedOut
    else if (email != null &&
        email.isNotEmpty &&
        email != accountDisplayName(entry, l10n))
      email,
    entry.serverName,
  ].join(' · ');
}

/// The line under an account listed beneath its server: that it needs a
/// sign-in, else its email when the name above is not already that; null
/// when there is nothing to add.
String? accountSubtitle(OpenWebUiAccountEntry entry, AppLocalizations l10n) {
  if (!entry.hasSession) return l10n.accountsSignedOut;
  final email = entry.summary.email?.trim();
  if (email == null || email.isEmpty) return null;
  return email == accountDisplayName(entry, l10n) ? null : email;
}

/// What to call the server a saved account's [config] reaches: what the
/// account list calls the server [accounts] file that account under.
///
/// [config] keeps the name the server was saved under when an address is
/// edited, since renaming it would rebuild the connection. Until the account
/// is listed, the route [config] is on stands for all of the server's.
String configServerDisplayName(
  ServerConfig config,
  List<OpenWebUiAccountEntry>? accounts,
) {
  final saved = accounts?.where((entry) => entry.id == config.id).firstOrNull;
  if (saved != null) return saved.serverName;
  return serverDisplayName(
    OpenWebUiServer(
      id: config.id,
      name: config.name,
      endpoints: [OpenWebUiEndpoint(id: config.id, url: config.url)],
    ),
  );
}

/// What kind of provider a Direct profile reaches.
String directProviderName(
  DirectConnectionProfile profile,
  AppLocalizations l10n,
) {
  if (profile.adapterKey == kOllamaAdapterKey) return l10n.ollama;
  if (profile.isOpenRouter) return l10n.openRouterProviderName;
  return l10n.openAICompatible;
}

/// Whom Settings' account card is for.
enum AccountCardKind { openWebUi, hermes, direct, libreChat }

/// What Settings' account card says: whom it is for -- the LibreChat
/// account in charge of the Chats tab ([libreChatPrimary]), else the Open
/// WebUI account signed in, named [signedInName], else the Hermes
/// connection in use, else Direct -- then who or where that is, and how many
/// other accounts and connections there are to switch to.
///
/// An account is told by its email ([signedInEmail] for Open WebUI), as a
/// mail or cloud account is in Settings; the server it is on, which may be
/// no more than an address, stands in only when there is no email.
///
/// A card that opens its own profile rather than the list of accounts leaves
/// the others out ([countsOthers] false): a row of its own leads to them.
///
/// [hermesInUseId] is null while Hermes is off.
({AccountCardKind kind, String title, String? subtitle}) accountCardSummary(
  AppLocalizations l10n, {
  required String? signedInName,
  String? signedInEmail,
  required List<OpenWebUiAccountEntry> accounts,
  required List<HermesConnectionProfile> hermesConnections,
  required String? hermesInUseId,
  bool countsOthers = true,
  LibreChatAccount? libreChatPrimary,
  List<LibreChatAccount> libreChatAccounts = const [],
}) {
  final hermes = hermesConnections
      .where((connection) => connection.id == hermesInUseId)
      .firstOrNull;
  final AccountCardKind kind;
  final String title;
  final String? place;
  if (libreChatPrimary != null) {
    kind = AccountCardKind.libreChat;
    title = libreChatPrimary.displayName;
    final email = libreChatPrimary.email?.trim();
    place = email != null && email.isNotEmpty && email != title
        ? email
        : libreChatServerName(libreChatPrimary, accounts: libreChatAccounts);
  } else if (signedInName != null) {
    kind = AccountCardKind.openWebUi;
    title = signedInName;
    final active = accounts.where((entry) => entry.isActive).firstOrNull;
    final email = (signedInEmail ?? active?.summary.email)?.trim();
    place = email != null && email.isNotEmpty && email != signedInName
        ? email
        : active?.serverName;
  } else if (hermes != null) {
    kind = AccountCardKind.hermes;
    title = hermes.name;
    place = l10n.hermesAgentSettingsTitle;
  } else {
    kind = AccountCardKind.direct;
    title = l10n.directConnectionsTitle;
    place = null;
  }
  final others =
      accounts
          .where(
            (entry) => kind != AccountCardKind.openWebUi || !entry.isActive,
          )
          .length +
      hermesConnections
          .where(
            (connection) =>
                kind != AccountCardKind.hermes || connection.id != hermes!.id,
          )
          .length +
      libreChatAccounts
          .where((account) => account.id != libreChatPrimary?.id)
          .length;
  final subtitle = [
    ?place,
    if (countsOthers && others > 0) '+$others',
  ].join(' ');
  return (
    kind: kind,
    title: title,
    subtitle: subtitle.isEmpty ? null : subtitle,
  );
}
