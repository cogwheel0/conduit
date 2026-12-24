import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

/// Why a connection form cannot be tested or saved yet.
enum HermesConnectionValidationIssue {
  invalidUrl,
  credentialsReentryRequired,

  /// The connection moves to another server, and a saved access header or
  /// session token has no value for that one yet.
  savedSecretsLeftBehind,
}

/// What a Hermes connection editor holds: its fields as typed, and which of
/// its secrets were touched. The phone's editor and the desktop's send the
/// same thing, so a draft is built from it in one place
/// ([buildHermesConnectionDraft]).
///
/// A secret field left untouched keeps the saved secret, unless the server's
/// origin changed: secrets never follow a connection to another server.
final class HermesConnectionForm {
  const HermesConnectionForm({
    this.connectionId,
    this.name = '',
    this.nameDirty = false,
    this.nameSource,
    required this.url,
    this.mode = HermesBackendMode.responsesApi,
    this.desktopAuthKind = HermesDesktopAuthKind.legacyToken,
    this.desktopProfile = 'default',
    this.allowSelfSignedCertificates = false,
    this.tailscaleRouting = ServerTailscaleRouting.auto,
    this.plainHttpConsentOrigin,
    this.apiKey = '',
    this.apiKeyDirty = false,
    this.sessionKey = '',
    this.sessionKeyDirty = false,
    this.legacyToken = '',
    this.desktopCredentialsDirty = false,
    this.accessHeaders = const {},
    this.askedHeaders = const [],
  });

  /// The saved connection being edited; null for a new one.
  final String? connectionId;
  final String name;

  /// The name was edited: it is saved (an empty one derives from the URL).
  /// Untouched, the saved name stays.
  final bool nameDirty;
  final HermesConnectionNameSource? nameSource;
  final String url;
  final HermesBackendMode mode;
  final HermesDesktopAuthKind desktopAuthKind;
  final String desktopProfile;
  final bool allowSelfSignedCertificates;
  final ServerTailscaleRouting tailscaleRouting;

  /// The origin the user agreed, in this form, to send credentials to
  /// without encryption; null keeps the saved agreement.
  final String? plainHttpConsentOrigin;
  final String apiKey;
  final bool apiKeyDirty;
  final String sessionKey;
  final bool sessionKeyDirty;
  final String legacyToken;

  /// The Desktop Gateway's credentials (its legacy token, its access
  /// headers) were edited.
  final bool desktopCredentialsDirty;
  final Map<String, String> accessHeaders;

  /// The headers known from another server that have no value for this one.
  final List<String> askedHeaders;
}

/// The server [url] names, as typed over [savedUrl]; null when it can't be
/// read.
String? hermesServer(String url, {String? savedUrl}) =>
    HermesConfig.connectionOrigin(networkAddress(url.trim(), saved: savedUrl));

bool hermesServerChanged(String savedUrl, String url) =>
    HermesConfig.connectionOrigin(savedUrl) !=
    hermesServer(url, savedUrl: savedUrl);

/// The draft [form] makes of [saved], the connection as stored: what a test
/// probes and a save persists.
HermesConnectionDraft buildHermesConnectionDraft(
  HermesConfig saved,
  HermesConnectionForm form,
) {
  final trimmedUrl = networkAddress(form.url.trim(), saved: saved.baseUrl);
  final originChanged = hermesServerChanged(saved.baseUrl, form.url);
  final trimmedApiKey = form.apiKey.trim();
  final trimmedSessionKey = form.sessionKey.trim();
  final trimmedLegacyToken = form.legacyToken.trim();
  final previousDesktop = saved.desktopCredentials;
  final nextDesktop = originChanged
      ? HermesDesktopCredentials(
          legacyToken: trimmedLegacyToken.isEmpty ? null : trimmedLegacyToken,
          accessHeaders: form.accessHeaders,
        )
      : form.desktopCredentialsDirty
      ? HermesDesktopCredentials(
          legacyToken: trimmedLegacyToken.isEmpty
              ? previousDesktop?.legacyToken
              : trimmedLegacyToken,
          nativeTokens: previousDesktop?.nativeTokens,
          accessHeaders: form.accessHeaders,
        )
      : previousDesktop;
  return HermesConnectionDraft(
    config: HermesConfig(
      enabled: true,
      connectionId: form.connectionId,
      // Null keeps the saved name; an empty one derives it from the URL.
      name: form.nameDirty ? form.name.trim() : null,
      baseUrl: trimmedUrl,
      mode: form.mode,
      desktopAuthKind: form.desktopAuthKind,
      desktopProfile: form.desktopProfile,
      allowSelfSignedCertificates: form.allowSelfSignedCertificates,
      tailscaleRouting: form.tailscaleRouting,
      // Agreed to for the address as typed: it goes with its network form.
      plainHttpConsentOrigin:
          form.plainHttpConsentOrigin != null &&
              form.plainHttpConsentOrigin ==
                  HermesConfig.plainHttpOrigin(form.url)
          ? HermesConfig.plainHttpOrigin(trimmedUrl)
          : form.plainHttpConsentOrigin ?? saved.plainHttpConsentOrigin,
      apiKey: originChanged || form.apiKeyDirty
          ? (trimmedApiKey.isEmpty ? null : trimmedApiKey)
          : saved.apiKey,
      sessionKey: originChanged
          ? (form.sessionKeyDirty && trimmedSessionKey.isNotEmpty
                ? trimmedSessionKey
                : null)
          : form.sessionKeyDirty
          ? (trimmedSessionKey.isEmpty ? null : trimmedSessionKey)
          : saved.sessionKey,
      desktopCredentials: nextDesktop,
    ),
    apiKeyChanged: originChanged || form.apiKeyDirty,
    sessionKeyChanged: originChanged || form.sessionKeyDirty,
    desktopCredentialsChanged: originChanged || form.desktopCredentialsDirty,
    nameSource: form.nameDirty ? form.nameSource : null,
  );
}

/// Why [form] cannot be tested or saved against [saved], or null when it
/// can: a URL Hermes cannot use, an API server with no key (a key left
/// behind on another server must be typed again), or a header or session
/// token left behind.
HermesConnectionValidationIssue? validateHermesConnectionForm(
  HermesConfig saved,
  HermesConnectionForm form,
) {
  final trimmedUrl = networkAddress(form.url.trim(), saved: saved.baseUrl);
  if (HermesConfig.connectionOrigin(trimmedUrl) == null ||
      trimmedUrl.length > kMaxHermesBaseUrlCharacters) {
    return HermesConnectionValidationIssue.invalidUrl;
  }
  final draft = buildHermesConnectionDraft(saved, form).config;
  if (draft.mode == HermesBackendMode.responsesApi &&
      (draft.apiKey?.trim().isEmpty ?? true)) {
    return HermesConnectionValidationIssue.credentialsReentryRequired;
  }
  final another = hermesServerChanged(saved.baseUrl, form.url);
  final tokenLeftBehind =
      another &&
      draft.mode == HermesBackendMode.desktopGateway &&
      draft.desktopAuthKind == HermesDesktopAuthKind.legacyToken &&
      (saved.desktopCredentials?.legacyToken?.isNotEmpty ?? false) &&
      draft.desktopCredentials?.legacyToken == null;
  return tokenLeftBehind || form.askedHeaders.isNotEmpty
      ? HermesConnectionValidationIssue.savedSecretsLeftBehind
      : null;
}

/// What keeps [form] from being tested or saved because its address is now
/// another server's: said as soon as the address changes, not first when
/// Save or Test Connection is chosen.
HermesConnectionValidationIssue? hermesSecretsToReenter(
  HermesConfig saved,
  HermesConnectionForm form,
) {
  if (!hermesServerChanged(saved.baseUrl, form.url)) return null;
  return switch (validateHermesConnectionForm(saved, form)) {
    HermesConnectionValidationIssue.savedSecretsLeftBehind =>
      HermesConnectionValidationIssue.savedSecretsLeftBehind,
    HermesConnectionValidationIssue.credentialsReentryRequired
        when saved.apiKey?.trim().isNotEmpty ?? false =>
      HermesConnectionValidationIssue.credentialsReentryRequired,
    _ => null,
  };
}
