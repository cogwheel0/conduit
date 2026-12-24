import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/network/edited_secrets.dart';

import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';

import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_workflow.dart';

import 'direct_custom_headers_controller.dart';

/// Owns editable direct-connection fields, draft validation, and presentation
/// preferences. Persistence and operation state belong to the workflow.
final class DirectConnectionEditorForm extends ChangeNotifier
    implements DirectEditorFields {
  DirectConnectionEditorForm({
    required this.mode,
    this.defaultName = 'My provider',
  }) {
    headers = DirectCustomHeadersController(
      onChanged: _handleHeaderChanged,
      apiKeyHeader: () =>
          authentication == DirectAuthenticationMode.apiKeyHeader,
      secrets: () => _secrets,
    );
    name.addListener(_generalTextChanged);
    baseUrl.addListener(_baseUrlTextChanged);
    apiKey.addListener(_apiKeyTextChanged);
    apiVersion.addListener(_generalTextChanged);
    modelIdPrefix.addListener(_generalTextChanged);
    tags.addListener(_generalTextChanged);
    models.addListener(_generalTextChanged);
  }

  final DirectConnectionEditorMode mode;

  /// Localized name prefilled for a new OpenAI-compatible connection.
  final String defaultName;

  int _draftRevision = 0;

  late final DirectCustomHeadersController headers;

  final name = TextEditingController();
  final baseUrl = TextEditingController();
  final apiKey = TextEditingController();
  final apiVersion = TextEditingController();
  final modelIdPrefix = TextEditingController();
  final tags = TextEditingController();
  final models = TextEditingController();

  DirectConnectionProfile? _savedProfile;
  DirectAuthenticationMode? _savedAuthentication;
  String _adapterKey = kOpenAiCompatibleAdapterKey;
  String _providerPreset = kOpenAiCompatibleAdapterKey;
  DirectOpenAiApiMode _openAiApiMode = DirectOpenAiApiMode.chatCompletions;
  bool _openAiApiModePicked = false;
  DirectAuthenticationMode _authentication = DirectAuthenticationMode.bearer;
  ServerTailscaleRouting _tailscaleRouting = ServerTailscaleRouting.auto;
  bool _enabled = true;
  var _secrets = EditedSecrets();
  bool _showApiKey = false;
  bool _showAdvancedSettings = false;
  bool _originSecretsConfirmed = false;
  bool _updatingTextFields = false;
  DirectDraftErrors _errors = const DirectDraftErrors();

  TextEditingController get headerName => headers.name;
  TextEditingController get headerValue => headers.value;
  FocusNode get headerValueFocusNode => headers.valueFocusNode;
  Map<String, String> get customHeaders => headers.headers;
  @override
  DirectConnectionProfile? get savedProfile => _savedProfile;
  DirectAuthenticationMode? get savedAuthentication => _savedAuthentication;
  String get adapterKey => _adapterKey;
  String get providerPreset => _providerPreset;
  DirectOpenAiApiMode get openAiApiMode => _openAiApiMode;
  @override
  DirectAuthenticationMode get authentication => _authentication;
  ServerTailscaleRouting get tailscaleRouting => _tailscaleRouting;
  bool get enabled => _enabled;
  bool get apiKeyDirty => _secrets.isTyped(SecretField.key);
  bool get showApiKey => _showApiKey;
  bool get showAdvancedSettings => _showAdvancedSettings;
  @override
  bool get originSecretsConfirmed => _originSecretsConfirmed;
  DirectDraftErrors get errors => _errors;
  DirectHeaderValidationError? get headerError {
    final conflict = _draftSnapshot.conflictingHeader;
    return headers.error ??
        (conflict == null
            ? null
            : DirectHeaderValidationError(
                DirectHeaderValidationIssue.reservedName,
                headerName: conflict,
              ));
  }

  bool get isOllama => adapterKey == kOllamaAdapterKey;
  bool get isOpenRouter => providerPreset == kOpenRouterProviderPreset;
  DirectConnectionEditorPolicy get policy => mode.policy;
  bool get canSelectApiKeyHeader => policy.allowsAuthentication(
    DirectAuthenticationMode.apiKeyHeader,
    isOpenRouter: isOpenRouter,
  );
  bool get canSelectNoAuthentication => policy.allowsAuthentication(
    DirectAuthenticationMode.none,
    isOpenRouter: isOpenRouter,
  );
  bool get canAddCustomHeader => headerName.text.trim().isNotEmpty;
  @override
  int get draftRevision => _draftRevision;

  @override
  bool get originChanged => directConnectionOriginChanged(
    savedProfile: savedProfile,
    baseUrl: baseUrl.text,
  );

  @override
  bool get savedHasOriginBoundSecrets =>
      savedProfile?.hasOriginBoundSecrets ?? false;

  bool get originBoundSecretsReviewed => directOriginSecretsReviewed(
    saved: savedProfile,
    originChanged: originChanged,
    apiKeyDirty: apiKeyDirty,
    headersAsk: _secrets.asking.isNotEmpty,
  );

  /// What is wrong with the address. That the server it names needs what is
  /// saved typed again is said while it does, not until the next try.
  DirectDraftValidationIssue? get urlIssue {
    const reenter = DirectDraftValidationIssue.credentialsReentryRequired;
    if (_secrets.server != null && !originBoundSecretsReviewed) return reenter;
    return errors.url == reenter ? null : errors.url;
  }

  bool get apiKeyRequired => _draftSnapshot.apiKeyRequired;

  bool get isReadyToSubmit => _draftSnapshot.isReadyToSubmit;

  @override
  void hydrate(
    DirectConnectionProfile? profile, {
    DirectAuthenticationMode? authentication,
  }) {
    _secrets = EditedSecrets(
      savedFor: profile?.origin,
      headers: profile?.customHeaders ?? const {},
    );
    headers.clearError();
    _updateTextFields(() {
      _savedProfile = profile;
      _savedAuthentication = authentication;
      if (profile == null) {
        name.text = defaultName;
        baseUrl.text = 'https://api.openai.com/v1';
        _followBaseUrlApiMode();
        return;
      }
      name.text = profile.name;
      baseUrl.text = profile.baseUrl;
      models.text = profile.manualModelIds.join('\n');
      apiVersion.text = profile.apiVersion ?? '';
      modelIdPrefix.text = profile.modelIdPrefix ?? '';
      tags.text = profile.tags.join(', ');
      _adapterKey = profile.adapterKey;
      _providerPreset = profile.isOpenRouter
          ? kOpenRouterProviderPreset
          : profile.adapterKey;
      _openAiApiMode = profile.openAiApiMode;
      _authentication =
          authentication ?? directAuthenticationForProfile(profile);
      _savedAuthentication = _authentication;
      _tailscaleRouting = profile.tailscaleRouting;
      _enabled = profile.enabled;
    });
    _followServer();
  }

  @override
  bool refreshBaseline(
    DirectConnectionProfile? profile, {
    required DirectAuthenticationMode? authentication,
  }) {
    final saved = savedProfile;
    if (profile == null || saved == null || saved.id != profile.id) {
      return false;
    }
    _savedProfile = profile;
    _savedAuthentication = authentication;
    return true;
  }

  void setEnabled(bool value) {
    if (enabled == value) return;
    _enabled = value;
    _draftChanged();
  }

  void setTailscaleRouting(ServerTailscaleRouting value) {
    if (_tailscaleRouting == value) return;
    _tailscaleRouting = value;
    _draftChanged();
  }

  void selectProviderPreset(
    String value, {
    required String ollamaDefaultName,
    required String openRouterDefaultName,
  }) {
    if (providerPreset == value) return;
    _providerPreset = value;
    _adapterKey = value == kOllamaAdapterKey
        ? kOllamaAdapterKey
        : kOpenAiCompatibleAdapterKey;
    _authentication = DirectAuthenticationMode.bearer;
    _openAiApiMode = DirectOpenAiApiMode.chatCompletions;
    _openAiApiModePicked = false;
    _updateTextFields(() {
      baseUrl.text = switch (value) {
        kOllamaAdapterKey => 'https://ollama.com',
        kOpenRouterProviderPreset => kOpenRouterApiBaseUrl,
        _ => 'https://api.openai.com/v1',
      };
      _followBaseUrlApiMode();
      if (mode.isNew &&
          (name.text == defaultName ||
              name.text == ollamaDefaultName ||
              name.text == openRouterDefaultName)) {
        name.text = switch (value) {
          kOllamaAdapterKey => ollamaDefaultName,
          kOpenRouterProviderPreset => openRouterDefaultName,
          _ => defaultName,
        };
      }
    });
    _followServer();
    _originSecretsConfirmed = false;
    _draftChanged();
  }

  void setAuthentication(DirectAuthenticationMode value) {
    if (authentication == value ||
        !policy.allowsAuthentication(value, isOpenRouter: isOpenRouter)) {
      return;
    }
    headers.clearError();
    _authentication = value;
    _secrets.type(SecretField.key, apiKey.text);
    _originSecretsConfirmed = false;
    _errors = errors.copyWith(clearApiKey: true, clearForm: true);
    _draftChanged();
  }

  void setOpenAiApiMode(DirectOpenAiApiMode value) {
    _openAiApiModePicked = true;
    if (openAiApiMode == value) return;
    _openAiApiMode = value;
    _draftChanged();
  }

  /// A new OpenAI-compatible connection to the OpenAI platform starts on
  /// Responses, which takes a reasoning effort beside tools; any other server
  /// starts on Chat Completions. Saved connections and a mode the person
  /// picked are left alone.
  void _followBaseUrlApiMode() {
    if (!mode.isNew ||
        _openAiApiModePicked ||
        adapterKey != kOpenAiCompatibleAdapterKey) {
      return;
    }
    _openAiApiMode = isOpenAiPlatformBaseUrl(baseUrl.text)
        ? DirectOpenAiApiMode.responses
        : DirectOpenAiApiMode.chatCompletions;
  }

  void setShowApiKey(bool value) {
    if (showApiKey == value) return;
    _showApiKey = value;
    notifyListeners();
  }

  void setShowAdvancedSettings(bool value) {
    if (showAdvancedSettings == value) return;
    _showAdvancedSettings = value;
    notifyListeners();
  }

  bool commitPendingCustomHeader() {
    final committed = headers.commitPending();
    if (!committed) _revealAdvancedSettings();
    return committed;
  }

  bool addCustomHeader() {
    final added = headers.add();
    if (!added && headers.error != null) _revealAdvancedSettings();
    return added;
  }

  void removeCustomHeader(String name) => headers.remove(name);

  @override
  DirectDraftBuildResult buildDraft({
    required bool validateFields,
    required String openWebUiFallbackName,
  }) {
    if (validateFields) {
      if (!commitPendingCustomHeader()) {
        return DirectDraftBuildResult(errors: errors);
      }
      _secrets.claim();
    }
    final draft = _draftSnapshot;
    final result = draft.build(openWebUiFallbackName: openWebUiFallbackName);
    _errors = result.errors;
    if (validateFields && errors.hasAny) notifyListeners();
    return result;
  }

  DirectConnectionDraft get _draftSnapshot => DirectConnectionDraft(
    mode: mode,
    savedProfile: savedProfile,
    savedAuthentication: savedAuthentication,
    adapterKey: adapterKey,
    providerPreset: providerPreset,
    openAiApiMode: openAiApiMode,
    authentication: authentication,
    enabled: enabled,
    apiKeyDirty: apiKeyDirty,
    originBoundSecretsReviewed: originBoundSecretsReviewed,
    name: name.text,
    baseUrl: baseUrl.text,
    apiKey: apiKey.text,
    apiVersion: apiVersion.text,
    modelIdPrefix: modelIdPrefix.text,
    tags: tags.text,
    models: models.text,
    customHeaders: customHeaders,
    tailscaleRouting: tailscaleRouting,
  );

  @override
  void confirmOriginSecrets() {
    if (originSecretsConfirmed) return;
    _originSecretsConfirmed = true;
    notifyListeners();
  }

  void _generalTextChanged() {
    if (_updatingTextFields) return;
    _errors = const DirectDraftErrors();
    headers.clearError();
    _draftChanged();
  }

  String? _serverOf(String url) => DirectConnectionProfile.originOf(
    normalizeDirectBaseUrl(url, savedProfile),
  );

  /// The key field holds what was typed for the server the address names.
  void _followServer() {
    _secrets.server = _serverOf(baseUrl.text);
    final key = _secrets.text(SecretField.key);
    if (apiKey.text != key) _updateTextFields(() => apiKey.text = key);
  }

  void _baseUrlTextChanged() {
    if (_updatingTextFields) return;
    _originSecretsConfirmed = false;
    _followServer();
    _followBaseUrlApiMode();
    _generalTextChanged();
  }

  void _apiKeyTextChanged() {
    if (_updatingTextFields) return;
    _secrets.type(SecretField.key, apiKey.text);
    _originSecretsConfirmed = false;
    _errors = errors.copyWith(clearApiKey: true, clearForm: true);
    _draftChanged();
  }

  void _handleHeaderChanged(DirectCustomHeadersChange change) {
    if (change == DirectCustomHeadersChange.collection) {
      _originSecretsConfirmed = false;
    }
    _errors = errors.copyWith(clearForm: true);
    _draftChanged();
  }

  void _revealAdvancedSettings() {
    if (showAdvancedSettings) return;
    _showAdvancedSettings = true;
    notifyListeners();
  }

  void _draftChanged() {
    _draftRevision += 1;
    notifyListeners();
  }

  void _updateTextFields(VoidCallback update) {
    _updatingTextFields = true;
    try {
      update();
    } finally {
      _updatingTextFields = false;
    }
  }

  @override
  void dispose() {
    name.removeListener(_generalTextChanged);
    baseUrl.removeListener(_baseUrlTextChanged);
    apiKey.removeListener(_apiKeyTextChanged);
    apiVersion.removeListener(_generalTextChanged);
    modelIdPrefix.removeListener(_generalTextChanged);
    tags.removeListener(_generalTextChanged);
    models.removeListener(_generalTextChanged);
    name.dispose();
    baseUrl.dispose();
    apiKey.dispose();
    apiVersion.dispose();
    modelIdPrefix.dispose();
    tags.dispose();
    models.dispose();
    headers.dispose();
    super.dispose();
  }
}
