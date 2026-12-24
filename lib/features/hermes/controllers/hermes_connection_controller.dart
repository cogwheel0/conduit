import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/hermes/controllers/hermes_connection_workflow.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/network/edited_secrets.dart';

export 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
export 'package:conduit_core/features/hermes/models/hermes_connection_form.dart'
    show HermesConnectionValidationIssue;

export 'package:conduit_core/features/hermes/controllers/hermes_connection_workflow.dart';

/// Owns the Hermes connection draft, validation, and ordered workflow.
///
/// Edits the saved connection named by `initialConfig.connectionId`, or a new
/// one when that is null; [connectionId] picks up the id once it is saved.
final class HermesConnectionController extends HermesConnectionWorkflow
    with ChangeNotifier {
  HermesConnectionController({
    required HermesConfig initialConfig,
    required super.gateway,
    HermesConnectionNameSource? initialNameSource,
  }) : name = TextEditingController(text: initialConfig.name ?? ''),
       _nameSource =
           initialNameSource ??
           (initialConfig.name == null
               ? HermesConnectionNameSource.derived
               : HermesConnectionNameSource.user),
       url = TextEditingController(text: initialConfig.baseUrl),
       _previousUrl = initialConfig.baseUrl,
       _mode = initialConfig.mode,
       _desktopAuthKind = initialConfig.desktopAuthKind,
       _desktopProfile = initialConfig.desktopProfile,
       _allowSelfSignedCertificates = initialConfig.allowSelfSignedCertificates,
       _tailscaleRouting = initialConfig.tailscaleRouting,
       _plainHttpConsentOrigin = initialConfig.plainHttpConsentOrigin,
       super(connectionId: initialConfig.connectionId) {
    _holdSecretsOf(initialConfig);
  }

  final TextEditingController name;
  HermesConnectionNameSource _nameSource;
  final TextEditingController url;

  /// The server URL before its latest edit: a name it gave follows the edit.
  String _previousUrl;
  final TextEditingController apiKey = TextEditingController();
  final TextEditingController sessionKey = TextEditingController();
  final TextEditingController desktopLegacyToken = TextEditingController();
  HermesBackendMode _mode;
  HermesDesktopAuthKind _desktopAuthKind;
  String _desktopProfile;
  bool _allowSelfSignedCertificates;
  ServerTailscaleRouting _tailscaleRouting;

  /// The origin the user agreed to send credentials to unencrypted.
  String? _plainHttpConsentOrigin;
  late EditedSecrets _secrets;
  late String _savedUrl;

  HermesConnectionNameSource get nameSource => _nameSource;
  HermesBackendMode get mode => _mode;
  HermesDesktopAuthKind get desktopAuthKind => _desktopAuthKind;
  String get desktopProfile => _desktopProfile;
  bool get allowSelfSignedCertificates => _allowSelfSignedCertificates;
  ServerTailscaleRouting get tailscaleRouting => _tailscaleRouting;

  /// The access headers as the form lists them for the address typed.
  Map<String, EditedHeader> get accessHeaders => _secrets.headers;

  /// Whether the address typed is another server's than the saved one's.
  bool get serverChanged => _secrets.elsewhere;

  void _holdSecretsOf(HermesConfig saved) {
    _savedUrl = saved.baseUrl;
    _secrets = EditedSecrets(
      savedFor: HermesConfig.connectionOrigin(saved.baseUrl),
      headers: saved.accessHeaders,
    )..server = hermesServer(url.text, savedUrl: _savedUrl);
  }

  /// Records the user's agreement to send credentials unencrypted to the
  /// draft URL's origin; editing the URL to another one asks again.
  void grantPlainHttpConsent() {
    _plainHttpConsentOrigin = HermesConfig.plainHttpOrigin(url.text);
  }

  /// The form as typed, for core's draft rules.
  @override
  HermesConnectionForm get form => HermesConnectionForm(
    connectionId: connectionId,
    name: name.text,
    nameDirty: nameDirty,
    nameSource: _nameSource,
    url: url.text,
    mode: _mode,
    desktopAuthKind: _desktopAuthKind,
    desktopProfile: _desktopProfile,
    allowSelfSignedCertificates: _allowSelfSignedCertificates,
    tailscaleRouting: _tailscaleRouting,
    plainHttpConsentOrigin: _plainHttpConsentOrigin,
    apiKey: _secrets.text(SecretField.key),
    apiKeyDirty: _secrets.isTyped(SecretField.key),
    sessionKey: _secrets.text(SecretField.memoryKey),
    sessionKeyDirty: _secrets.isTyped(SecretField.memoryKey),
    legacyToken: _secrets.text(SecretField.token),
    desktopCredentialsDirty:
        _secrets.isTyped(SecretField.token) || _secrets.headersEdited,
    accessHeaders: _secrets.toSend,
    askedHeaders: _secrets.asking,
  );

  void markNameChanged() {
    _nameSource = HermesConnectionNameSource.user;
    markDraftChanged(nameDirty: true);
  }

  void markUrlChanged() {
    // Saving names the connection after its new host when the old one gave
    // its name, so the name shown follows the URL as it is edited.
    if (HermesConnectionProfile.nameFollowsUrl(
      name.text,
      _nameSource,
      _previousUrl,
    )) {
      name.text = HermesConnectionProfile.deriveName(url.text);
    }
    _previousUrl = url.text;
    _secrets.server = hermesServer(url.text, savedUrl: _savedUrl);
    for (final MapEntry(:key, :value) in _secretFields.entries) {
      final text = _secrets.text(key);
      if (value.text != text) value.text = text;
    }
    markDraftChanged();
  }

  late final _secretFields = {
    SecretField.key: apiKey,
    SecretField.token: desktopLegacyToken,
    SecretField.memoryKey: sessionKey,
  };

  void _markTyped(SecretField field) {
    _secrets.type(field, _secretFields[field]!.text);
    markDraftChanged();
  }

  void markApiKeyChanged() => _markTyped(SecretField.key);

  void markSessionKeyChanged() => _markTyped(SecretField.memoryKey);

  void markDesktopLegacyTokenChanged() => _markTyped(SecretField.token);

  @override
  void draftUsed() => _secrets.claim();

  void setMode(HermesBackendMode value) {
    if (_mode == value) return;
    _mode = value;
    markDraftChanged();
  }

  void setDesktopAuthKind(HermesDesktopAuthKind value) {
    if (_desktopAuthKind == value) return;
    _desktopAuthKind = value;
    markDraftChanged();
  }

  void setDesktopProfile(String value) {
    final normalized = hermesProfileChange(_desktopProfile, value);
    if (normalized == null) return;
    _desktopProfile = normalized;
    markDraftChanged();
  }

  void setAllowSelfSignedCertificates(bool value) {
    if (_allowSelfSignedCertificates == value) return;
    _allowSelfSignedCertificates = value;
    markDraftChanged();
  }

  void setTailscaleRouting(ServerTailscaleRouting value) {
    if (_tailscaleRouting == value) return;
    _tailscaleRouting = value;
    markDraftChanged();
  }

  /// Adds the header [name], or gives the listed one [value]. What is wrong
  /// with it, or null.
  String? setAccessHeader(String name, String value) {
    final error = HermesConfig.validateAccessHeaders({
      for (final MapEntry(:key, value: header) in accessHeaders.entries)
        key: header.value,
      name: value,
    });
    if (error != null) return error;
    _secrets.type(name, value);
    // Native PKCE cannot traverse a header-protected gateway.
    if (value.isNotEmpty &&
        _mode == HermesBackendMode.desktopGateway &&
        _desktopAuthKind == HermesDesktopAuthKind.nativePkce) {
      _desktopAuthKind = HermesDesktopAuthKind.dashboardCookie;
    }
    markDraftChanged();
    return null;
  }

  /// Gives the header [name] its value for this server. One that a header
  /// cannot carry is not kept: the header asks again.
  String? answerAccessHeader(String name, String value) {
    if (accessHeaders[name]?.asked != true) return null;
    final error = setAccessHeader(name, value);
    if (error != null) setAccessHeader(name, '');
    return error;
  }

  void removeAccessHeader(String name) {
    _secrets.type(name, null);
    markDraftChanged();
  }

  @override
  void useSuggestedName(String suggestion) {
    name.text = suggestion;
    _nameSource = HermesConnectionNameSource.server;
  }

  @override
  void resetPersistedFields(HermesConfig config) {
    _holdSecretsOf(config);
    apiKey.clear();
    sessionKey.clear();
    desktopLegacyToken.clear();
  }

  @override
  void dispose() {
    close();
    name.dispose();
    url.dispose();
    apiKey.dispose();
    sessionKey.dispose();
    desktopLegacyToken.dispose();
    super.dispose();
  }
}
