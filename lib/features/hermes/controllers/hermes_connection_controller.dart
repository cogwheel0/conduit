import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/hermes/controllers/hermes_connection_workflow.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/network/edited_headers.dart';

export 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
export 'package:conduit_core/features/hermes/models/hermes_connection_form.dart'
    show HermesConnectionValidationIssue;

export 'package:conduit_core/features/hermes/controllers/hermes_connection_workflow.dart';

typedef _TypedSecrets = ({
  String apiKey,
  bool apiKeyDirty,
  String sessionKey,
  bool sessionKeyDirty,
  String legacyToken,
});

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
       _savedUrl = initialConfig.baseUrl,
       _accessHeaders = EditedHeaders.saved(initialConfig.accessHeaders),
       super(connectionId: initialConfig.connectionId);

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
  String _savedUrl;
  EditedHeaders _accessHeaders;
  var _secrets = SecretsByServer<_TypedSecrets>();

  HermesConnectionNameSource get nameSource => _nameSource;
  HermesBackendMode get mode => _mode;
  HermesDesktopAuthKind get desktopAuthKind => _desktopAuthKind;
  String get desktopProfile => _desktopProfile;
  bool get allowSelfSignedCertificates => _allowSelfSignedCertificates;
  ServerTailscaleRouting get tailscaleRouting => _tailscaleRouting;
  EditedHeaders get accessHeaders => _accessHeaders;

  /// Whether the address typed is another server's: nothing saved for the old
  /// one goes there.
  bool get serverChanged => hermesServerChanged(_savedUrl, url.text);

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
    apiKey: apiKey.text,
    apiKeyDirty: apiKeyDirty,
    sessionKey: sessionKey.text,
    sessionKeyDirty: sessionKeyDirty,
    legacyToken: desktopLegacyToken.text,
    desktopCredentialsDirty: desktopCredentialsDirty,
    accessHeaders: _accessHeaders,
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
    final typed = _secrets.follow(
      another: connectionId != null && serverChanged,
      now: (
        apiKey: apiKey.text,
        apiKeyDirty: apiKeyDirty,
        sessionKey: sessionKey.text,
        sessionKeyDirty: sessionKeyDirty,
        legacyToken: desktopLegacyToken.text,
      ),
    );
    apiKey.text = typed.apiKey;
    sessionKey.text = typed.sessionKey;
    desktopLegacyToken.text = typed.legacyToken;
    markDraftChanged(
      apiKeyDirty: typed.apiKeyDirty,
      sessionKeyDirty: typed.sessionKeyDirty,
    );
  }

  void markApiKeyChanged() => markDraftChanged(apiKeyDirty: true);

  void markSessionKeyChanged() => markDraftChanged(sessionKeyDirty: true);

  void markDesktopLegacyTokenChanged() =>
      markDraftChanged(desktopCredentialsDirty: true);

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
    final next = _accessHeaders.withValue(name, value, another: serverChanged);
    final error = HermesConfig.validateAccessHeaders({
      for (final MapEntry(:key, value: row) in next.rows.entries)
        key: row.typed ?? '',
    });
    if (error != null) return error;
    _accessHeaders = next;
    markDraftChanged(desktopCredentialsDirty: true);
    return null;
  }

  /// Gives the saved header [name] a value for another server; an empty one,
  /// or one a header cannot carry, lets it ask again.
  String? answerAccessHeader(String name, String value) {
    if (!serverChanged || _accessHeaders.rows[name]?.saved == null) return null;
    final error = setAccessHeader(name, value);
    if (error != null) setAccessHeader(name, '');
    return error;
  }

  void removeAccessHeader(String name) {
    _accessHeaders = _accessHeaders.without(name);
    markDraftChanged(desktopCredentialsDirty: true);
  }

  @override
  void useSuggestedName(String suggestion) {
    name.text = suggestion;
    _nameSource = HermesConnectionNameSource.server;
  }

  @override
  void resetPersistedFields(HermesConfig config) {
    _accessHeaders = EditedHeaders.saved(config.accessHeaders);
    _savedUrl = config.baseUrl;
    _secrets = SecretsByServer();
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
