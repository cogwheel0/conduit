import '../utils/server_version_compat.dart';

import 'package:meta/meta.dart';

/// What a chat says where the server would have the web client run the code.
/// The apps' own words for it are `codeInterpreterBrowserEngine`.
const String codeRunsInBrowserMessage =
    "This server runs code in the web browser, which Conduit can't do yet.";

/// Represents the available OAuth providers configured on the server.
@immutable
class OAuthProviders {
  const OAuthProviders({
    this.google,
    this.microsoft,
    this.github,
    this.oidc,
    this.feishu,
  });

  /// Google OAuth provider name (if enabled).
  final String? google;

  /// Microsoft OAuth provider name (if enabled).
  final String? microsoft;

  /// GitHub OAuth provider name (if enabled).
  final String? github;

  /// Generic OIDC provider name (if enabled).
  final String? oidc;

  /// Feishu OAuth provider name (if enabled).
  final String? feishu;

  /// Whether any OAuth provider is enabled.
  bool get hasAnyProvider =>
      google != null ||
      microsoft != null ||
      github != null ||
      oidc != null ||
      feishu != null;

  /// Returns the list of enabled provider keys.
  List<String> get enabledProviders => [
    if (google != null) 'google',
    if (microsoft != null) 'microsoft',
    if (github != null) 'github',
    if (oidc != null) 'oidc',
    if (feishu != null) 'feishu',
  ];

  /// Returns the display name for a provider.
  String getProviderDisplayName(String key) {
    return switch (key) {
      'google' => google ?? 'Google',
      'microsoft' => microsoft ?? 'Microsoft',
      'github' => github ?? 'GitHub',
      'oidc' => oidc ?? 'SSO',
      'feishu' => feishu ?? 'Feishu',
      _ => key,
    };
  }

  factory OAuthProviders.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const OAuthProviders();
    return OAuthProviders(
      google: json['google'] as String?,
      microsoft: json['microsoft'] as String?,
      github: json['github'] as String?,
      oidc: json['oidc'] as String?,
      feishu: json['feishu'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    if (google != null) 'google': google,
    if (microsoft != null) 'microsoft': microsoft,
    if (github != null) 'github': github,
    if (oidc != null) 'oidc': oidc,
    if (feishu != null) 'feishu': feishu,
  };
}

/// Describes a server TTS voice exposed by the backend.
@immutable
class BackendTtsVoice {
  const BackendTtsVoice({required this.id, required this.name, this.locale});

  final String id;
  final String name;
  final String? locale;

  factory BackendTtsVoice.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['name'] ?? '').toString().trim();
    final name = (json['name'] ?? json['id'] ?? '').toString().trim();
    final locale = (json['locale'] ?? json['language'])?.toString().trim();

    return BackendTtsVoice(
      id: id,
      name: name.isNotEmpty ? name : id,
      locale: locale != null && locale.isNotEmpty ? locale : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (locale != null) 'locale': locale,
  };
}

/// The rule for embedded pages where the server's own can't be read: nothing
/// loads, and nothing runs.
const String unreadableEmbedRule =
    "default-src 'none'; form-action 'none'; base-uri 'none'";

/// Subset of the backend `/api/config` response the app cares about.
@immutable
class BackendConfig {
  const BackendConfig({
    this.version,
    this.serverId,
    this.enableWebsocket,
    this.enableWebSearch,
    this.enableImageGeneration,
    this.enableDirectConnections,
    this.enableDirectIntegrations,
    this.enableMessageRating,
    this.enableUserWebhooks,
    this.enableCodeInterpreter,
    this.codeInterpreterEngine,
    this.enableCodeExecution,
    this.codeExecutionEngine,
    this.enableAutomations,
    this.enableCalendar,
    this.enableArtifacts,
    this.enableContextCompaction,
    this.enableMemories,
    this.enableAudioInput,
    this.enableAudioOutput,
    this.sttProvider,
    this.ttsProvider,
    this.ttsVoice,
    this.ttsSplitOn,
    this.ttsVoices = const [],
    this.defaultSttLocale,
    this.audioSampleRate,
    this.audioFrameSize,
    this.vadEnabled,
    this.enableRealtimeCall,
    this.realtimeCallModel,
    this.realtimeCallVoice,
    this.oauthProviders = const OAuthProviders(),
    this.enableLdap = false,
    this.enableLoginForm = true,
    this.authTrustedHeader = false,
    this.embedRule,
  });

  /// The Open WebUI server version string reported by `/api/config`
  /// (e.g. `0.10.1`). `null` when the server omitted it or it was not parsed.
  final String? version;

  /// Id of the [ServerConfig] this config was fetched from. The cached config
  /// is global (single key), so consumers that care about *which* server a
  /// version belongs to (e.g. the compatibility gate) compare this against the
  /// active server id and ignore the config when it doesn't match. `null` for
  /// configs fetched before this was tracked or never tagged.
  final String? serverId;

  /// Mirrors `features.enable_websocket` from OpenWebUI.
  final bool? enableWebsocket;

  /// Mirrors `features.enable_web_search` from OpenWebUI.
  final bool? enableWebSearch;

  /// Mirrors `features.enable_image_generation`. Null means the server did not
  /// say, which hides nothing.
  final bool? enableImageGeneration;

  /// Mirrors `features.enable_direct_connections` from OpenWebUI.
  final bool? enableDirectConnections;

  /// Mirrors `features.enable_direct_integrations`: whether users may keep
  /// personal tool servers and terminals in their own settings. Open WebUI's
  /// client shows that screen only when this is exactly true, so null (a
  /// server that does not report it) means unavailable.
  final bool? enableDirectIntegrations;

  /// Mirrors `features.enable_message_rating`. Null means the server did not
  /// say, which Open WebUI's own client reads as enabled.
  final bool? enableMessageRating;

  /// Mirrors `features.enable_user_webhooks`, which the server reports only to
  /// a signed-in account. Null means the server did not say, and Open WebUI's
  /// own client reads that as off, so callers treat only `true` as enabled.
  final bool? enableUserWebhooks;

  /// Mirrors `features.enable_code_interpreter`, reported only to a signed-in
  /// account. Open WebUI's own client offers the interpreter only when this is
  /// exactly true, so null (not reported) is not support.
  final bool? enableCodeInterpreter;

  /// Mirrors `code.interpreter_engine`, reported only to a signed-in account.
  /// The server runs `jupyter` itself; with `pyodide` it asks the browser to
  /// run the code, which this app does not do. Null means unknown.
  final String? codeInterpreterEngine;

  /// Mirrors `features.enable_code_execution`: whether a code block may be
  /// run (Run). Reported only to a signed-in account; Open WebUI's own
  /// client offers Run unless this is exactly false.
  final bool? enableCodeExecution;

  /// Mirrors `code.engine`, the engine Run uses, reported only to a
  /// signed-in account with the `user` or `admin` role. The server runs
  /// `jupyter` itself; with `pyodide` the browser runs the code, which this
  /// app does not do. Null means unknown.
  final String? codeExecutionEngine;

  /// Whether the server runs a code block itself when asked (Run on a
  /// Python block): code execution not turned off and its engine the
  /// server's Jupyter, as `POST /api/v1/utils/code/execute` requires.
  bool get runsCodeOnServer =>
      enableCodeExecution != false && codeExecutionEngine == 'jupyter';

  /// Mirrors `features.enable_automations`, which the server reports only to a
  /// signed-in account. Null means the server did not say; Open WebUI's own
  /// client reads that as off, so callers treat only `true` as enabled.
  final bool? enableAutomations;

  /// Mirrors `features.enable_calendar` (the server's `calendar.enable`),
  /// which the server reports only to a signed-in account. Null means the
  /// server did not say; Open WebUI's own client reads that as off, so callers
  /// treat only `true` as enabled.
  final bool? enableCalendar;

  /// Mirrors `features.enable_artifacts` (Open WebUI 0.14.1), which the server
  /// reports only to a signed-in account. Null, as from an older server, means
  /// off.
  final bool? enableArtifacts;

  /// Mirrors `features.enable_context_compaction`: the server can compact a
  /// long chat (`POST /api/v1/chats/{id}/compact`). Only `true` enables it.
  final bool? enableContextCompaction;

  /// Mirrors `features.enable_memories`, which only a signed-in read
  /// carries: whether the server's memories are on.
  final bool? enableMemories;

  final bool? enableAudioInput;
  final bool? enableAudioOutput;
  final String? sttProvider;
  final String? ttsProvider;
  final String? ttsVoice;
  final String? ttsSplitOn;
  final List<BackendTtsVoice> ttsVoices;
  final String? defaultSttLocale;
  final int? audioSampleRate;
  final int? audioFrameSize;
  final bool? vadEnabled;

  /// Mirrors `audio.realtime.enabled`: whether calls go through the server's
  /// realtime voice (Open WebUI 0.12). Reported only to a signed-in account;
  /// servers without realtime calls never send it, so only `true` enables it.
  final bool? enableRealtimeCall;

  /// Mirrors `audio.realtime.model`: the voice model realtime calls use.
  final String? realtimeCallModel;

  /// Mirrors `audio.realtime.voice`: the server's default realtime voice.
  final String? realtimeCallVoice;

  /// OAuth providers configured on the server.
  final OAuthProviders oauthProviders;

  /// Whether LDAP authentication is enabled on the server.
  final bool enableLdap;

  /// Whether the standard login form (email/password) is enabled.
  final bool enableLoginForm;

  /// Whether a proxy in front of the server signs people in with a header
  /// (`WEBUI_AUTH_TRUSTED_EMAIL_HEADER`).
  final bool authTrustedHeader;

  /// Mirrors `ui.iframe_csp`: the content security policy the server's admin
  /// set for pages made of someone else's HTML, empty for none. Only a
  /// signed-in read carries it; null when it wasn't said. One that can't be read
  /// is [unreadableEmbedRule].
  final String? embedRule;

  /// Whether SSO (OAuth) login is available.
  bool get hasSsoEnabled => oauthProviders.hasAnyProvider;

  /// Whether the server transcribes speech. Its STT engine `""` is its own
  /// Whisper, so an unnamed engine is a yes; `web` means the admin wants the
  /// browser to do it, which an app cannot, whatever [enableAudioInput] says.
  bool get transcribes =>
      sttProvider?.trim() != 'web' && (enableAudioInput ?? true);

  /// Whether the server said 0.14.2 or later: an app keeps a session it
  /// renews, and takes no pasted token. False when it said no version.
  bool get hasAppSessions =>
      ServerVersionCompat.knownAtLeast(
        version,
        ServerVersionCompat.nativeSessionsVersion,
      ) ==
      true;

  /// Whether the reported [version] is within the range this app supports.
  ///
  /// See [ServerVersionCompat]. Fails open for unknown/unparseable versions.
  bool get isVersionSupported => ServerVersionCompat.isSupported(version);

  /// Returns a copy with updated fields.
  BackendConfig copyWith({
    String? version,
    String? serverId,
    bool? enableWebsocket,
    bool? enableWebSearch,
    bool? enableImageGeneration,
    bool? enableDirectConnections,
    bool? enableDirectIntegrations,
    bool? enableMessageRating,
    bool? enableUserWebhooks,
    bool? enableCodeInterpreter,
    String? codeInterpreterEngine,
    bool? enableCodeExecution,
    String? codeExecutionEngine,
    bool? enableAutomations,
    bool? enableCalendar,
    bool? enableArtifacts,
    bool? enableContextCompaction,
    bool? enableMemories,
    bool? enableAudioInput,
    bool? enableAudioOutput,
    String? sttProvider,
    String? ttsProvider,
    String? ttsVoice,
    String? ttsSplitOn,
    List<BackendTtsVoice>? ttsVoices,
    String? defaultSttLocale,
    int? audioSampleRate,
    int? audioFrameSize,
    bool? vadEnabled,
    bool? enableRealtimeCall,
    String? realtimeCallModel,
    String? realtimeCallVoice,
    OAuthProviders? oauthProviders,
    bool? enableLdap,
    bool? enableLoginForm,
    bool? authTrustedHeader,
    String? embedRule,
  }) {
    return BackendConfig(
      version: version ?? this.version,
      serverId: serverId ?? this.serverId,
      enableWebsocket: enableWebsocket ?? this.enableWebsocket,
      enableWebSearch: enableWebSearch ?? this.enableWebSearch,
      enableImageGeneration:
          enableImageGeneration ?? this.enableImageGeneration,
      enableDirectConnections:
          enableDirectConnections ?? this.enableDirectConnections,
      enableDirectIntegrations:
          enableDirectIntegrations ?? this.enableDirectIntegrations,
      enableMessageRating: enableMessageRating ?? this.enableMessageRating,
      enableUserWebhooks: enableUserWebhooks ?? this.enableUserWebhooks,
      enableCodeInterpreter:
          enableCodeInterpreter ?? this.enableCodeInterpreter,
      codeInterpreterEngine:
          codeInterpreterEngine ?? this.codeInterpreterEngine,
      enableCodeExecution: enableCodeExecution ?? this.enableCodeExecution,
      codeExecutionEngine: codeExecutionEngine ?? this.codeExecutionEngine,
      enableAutomations: enableAutomations ?? this.enableAutomations,
      enableCalendar: enableCalendar ?? this.enableCalendar,
      enableArtifacts: enableArtifacts ?? this.enableArtifacts,
      enableContextCompaction:
          enableContextCompaction ?? this.enableContextCompaction,
      enableMemories: enableMemories ?? this.enableMemories,
      enableAudioInput: enableAudioInput ?? this.enableAudioInput,
      enableAudioOutput: enableAudioOutput ?? this.enableAudioOutput,
      sttProvider: sttProvider ?? this.sttProvider,
      ttsProvider: ttsProvider ?? this.ttsProvider,
      ttsVoice: ttsVoice ?? this.ttsVoice,
      ttsSplitOn: ttsSplitOn ?? this.ttsSplitOn,
      ttsVoices: ttsVoices ?? this.ttsVoices,
      defaultSttLocale: defaultSttLocale ?? this.defaultSttLocale,
      audioSampleRate: audioSampleRate ?? this.audioSampleRate,
      audioFrameSize: audioFrameSize ?? this.audioFrameSize,
      vadEnabled: vadEnabled ?? this.vadEnabled,
      enableRealtimeCall: enableRealtimeCall ?? this.enableRealtimeCall,
      realtimeCallModel: realtimeCallModel ?? this.realtimeCallModel,
      realtimeCallVoice: realtimeCallVoice ?? this.realtimeCallVoice,
      oauthProviders: oauthProviders ?? this.oauthProviders,
      enableLdap: enableLdap ?? this.enableLdap,
      enableLoginForm: enableLoginForm ?? this.enableLoginForm,
      authTrustedHeader: authTrustedHeader ?? this.authTrustedHeader,
      embedRule: embedRule ?? this.embedRule,
    );
  }

  /// Whether the backend only allows WebSocket transport.
  bool get websocketOnly => enableWebsocket == true;

  /// Whether the backend only allows HTTP polling transport.
  bool get pollingOnly => enableWebsocket == false;

  /// Whether the backend permits choosing WebSocket-only mode.
  bool get supportsWebsocketOnly => !pollingOnly;

  /// Whether the backend permits choosing polling fallback.
  bool get supportsPolling => !websocketOnly;

  /// Returns the enforced transport mode derived from backend policy.
  String? get enforcedTransportMode {
    if (websocketOnly) return 'ws';
    if (pollingOnly) return 'polling';
    return null;
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'version': version,
      'server_id': serverId,
      'enable_websocket': enableWebsocket,
      'enable_web_search': enableWebSearch,
      'enable_image_generation': enableImageGeneration,
      'enable_direct_connections': enableDirectConnections,
      'enable_direct_integrations': enableDirectIntegrations,
      'enable_message_rating': enableMessageRating,
      'enable_user_webhooks': enableUserWebhooks,
      'enable_code_interpreter': enableCodeInterpreter,
      'code_interpreter_engine': codeInterpreterEngine,
      'enable_code_execution': enableCodeExecution,
      'code_execution_engine': codeExecutionEngine,
      'enable_automations': enableAutomations,
      'enable_calendar': enableCalendar,
      'enable_artifacts': enableArtifacts,
      'enable_context_compaction': enableContextCompaction,
      'enable_memories': enableMemories,
      'enable_audio_input': enableAudioInput,
      'enable_audio_output': enableAudioOutput,
      'stt_provider': sttProvider,
      'tts_provider': ttsProvider,
      'tts_voice': ttsVoice,
      'tts_split_on': ttsSplitOn,
      'tts_voices': ttsVoices.map((voice) => voice.toJson()).toList(),
      'default_stt_locale': defaultSttLocale,
      'audio_sample_rate': audioSampleRate,
      'audio_frame_size': audioFrameSize,
      'vad_enabled': vadEnabled,
      'enable_realtime_call': enableRealtimeCall,
      'realtime_call_model': realtimeCallModel,
      'realtime_call_voice': realtimeCallVoice,
      'oauth': {'providers': oauthProviders.toJson()},
      'enable_ldap': enableLdap,
      'enable_login_form': enableLoginForm,
      'auth_trusted_header': authTrustedHeader,
      'embed_rule': ?embedRule,
    };
  }

  /// Whether an `/api/config` answer without a rule comes from a server that has
  /// no such setting. A server that has it says nothing of it to somebody who is
  /// not signed in, and to an account that waits for approval.
  ///
  /// The version says so in every answer. Before 0.6.27 no other would do: that
  /// server knows an account by its cookie alone, so the app is nobody to it.
  /// Where a proxy leaves the version out, what only a signed-in account is told
  /// does.
  static bool _hasNoEmbedRule(Map<String, dynamic> json, String? version) =>
      switch (ServerVersionCompat.knownAtLeast(
        version,
        ServerVersionCompat.embedRuleVersion,
      )) {
        final hasIt? => !hasIt,
        null => json['permissions'] is Map || json['audio'] is Map,
      };

  static BackendConfig fromJson(Map<String, dynamic> json) {
    String? version;
    String? serverId;
    bool? enableWebsocket;
    bool? enableWebSearch;
    bool? enableImageGeneration;
    bool? enableDirectConnections;
    bool? enableDirectIntegrations;
    bool? enableMessageRating;
    bool? enableUserWebhooks;
    bool? enableCodeInterpreter;
    String? codeInterpreterEngine;
    bool? enableCodeExecution;
    String? codeExecutionEngine;
    bool? enableAutomations;
    bool? enableCalendar;
    bool? enableArtifacts;
    bool? enableContextCompaction;
    bool? enableMemories;
    bool? enableAudioInput;
    bool? enableAudioOutput;
    String? sttProvider;
    String? ttsProvider;
    String? ttsVoice;
    String? ttsSplitOn;
    List<BackendTtsVoice> ttsVoices = const [];
    String? defaultSttLocale;
    int? audioSampleRate;
    int? audioFrameSize;
    bool? vadEnabled;
    bool? enableRealtimeCall;
    String? realtimeCallModel;
    String? realtimeCallVoice;
    OAuthProviders oauthProviders = const OAuthProviders();
    bool enableLdap = false;
    bool enableLoginForm = true;
    bool authTrustedHeader = false;

    final versionValue = json['version'];
    if (versionValue is String && versionValue.trim().isNotEmpty) {
      version = versionValue.trim();
    }

    final serverIdValue = json['server_id'];
    if (serverIdValue is String && serverIdValue.isNotEmpty) {
      serverId = serverIdValue;
    }

    // Try canonical format first
    final value = json['enable_websocket'];
    if (value is bool) {
      enableWebsocket = value;
    }
    final webSearchValue = json['enable_web_search'];
    if (webSearchValue is bool) {
      enableWebSearch = webSearchValue;
    }
    final imageGenerationValue = json['enable_image_generation'];
    if (imageGenerationValue is bool) {
      enableImageGeneration = imageGenerationValue;
    }
    final directConnectionsValue = json['enable_direct_connections'];
    if (directConnectionsValue is bool) {
      enableDirectConnections = directConnectionsValue;
    }
    final directIntegrationsValue = json['enable_direct_integrations'];
    if (directIntegrationsValue is bool) {
      enableDirectIntegrations = directIntegrationsValue;
    }
    final messageRatingValue = json['enable_message_rating'];
    if (messageRatingValue is bool) {
      enableMessageRating = messageRatingValue;
    }
    final userWebhooksValue = json['enable_user_webhooks'];
    if (userWebhooksValue is bool) {
      enableUserWebhooks = userWebhooksValue;
    }
    final codeInterpreterValue = json['enable_code_interpreter'];
    if (codeInterpreterValue is bool) {
      enableCodeInterpreter = codeInterpreterValue;
    }
    codeInterpreterEngine = _normalizeString(json['code_interpreter_engine']);
    final codeExecutionValue = json['enable_code_execution'];
    if (codeExecutionValue is bool) {
      enableCodeExecution = codeExecutionValue;
    }
    codeExecutionEngine = _normalizeString(json['code_execution_engine']);
    final automationsValue = json['enable_automations'];
    if (automationsValue is bool) {
      enableAutomations = automationsValue;
    }
    final calendarValue = json['enable_calendar'];
    if (calendarValue is bool) {
      enableCalendar = calendarValue;
    }
    final artifactsValue = json['enable_artifacts'];
    if (artifactsValue is bool) enableArtifacts = artifactsValue;
    final compactionValue = json['enable_context_compaction'];
    if (compactionValue is bool) {
      enableContextCompaction = compactionValue;
    }
    final memoriesValue = json['enable_memories'];
    if (memoriesValue is bool) enableMemories = memoriesValue;

    final audioIn = json['enable_audio_input'];
    if (audioIn is bool) enableAudioInput = audioIn;
    final audioOut = json['enable_audio_output'];
    if (audioOut is bool) enableAudioOutput = audioOut;

    final stt = json['stt_provider'];
    if (stt is String) sttProvider = stt;
    final tts = json['tts_provider'];
    if (tts is String) ttsProvider = tts;
    final ttsVoiceValue = json['tts_voice'];
    if (ttsVoiceValue is String) ttsVoice = ttsVoiceValue;
    final ttsSplitOnValue = json['tts_split_on'];
    if (ttsSplitOnValue is String) ttsSplitOn = ttsSplitOnValue;
    final ttsVoicesValue = json['tts_voices'];
    if (ttsVoicesValue is List) {
      ttsVoices = ttsVoicesValue
          .whereType<Map>()
          .map(
            (voice) => BackendTtsVoice.fromJson(voice.cast<String, dynamic>()),
          )
          .where((voice) => voice.id.isNotEmpty || voice.name.isNotEmpty)
          .toList(growable: false);
    }

    final defaultLocale = json['default_stt_locale'];
    if (defaultLocale is String) defaultSttLocale = defaultLocale;

    final sampleRate = json['audio_sample_rate'];
    if (sampleRate is int) audioSampleRate = sampleRate;
    final frameSize = json['audio_frame_size'];
    if (frameSize is int) audioFrameSize = frameSize;

    final vad = json['vad_enabled'];
    if (vad is bool) vadEnabled = vad;

    final realtimeCall = json['enable_realtime_call'];
    if (realtimeCall is bool) enableRealtimeCall = realtimeCall;
    realtimeCallModel = _normalizeString(json['realtime_call_model']);
    realtimeCallVoice = _normalizeString(json['realtime_call_voice']);

    final audio = _coerceJsonMap(json['audio']);
    final audioTts = _coerceJsonMap(audio?['tts']);
    final audioStt = _coerceJsonMap(audio?['stt']);
    final nestedTtsEngine = _normalizeString(audioTts?['engine']);
    final nestedTtsVoice = _normalizeString(audioTts?['voice']);
    final nestedTtsSplitOn = _normalizeString(audioTts?['split_on']);
    final nestedSttEngine = _normalizeString(audioStt?['engine']);
    ttsProvider ??= nestedTtsEngine;
    ttsVoice ??= nestedTtsVoice;
    ttsSplitOn ??= nestedTtsSplitOn;
    sttProvider ??= nestedSttEngine;
    final audioRealtime = _coerceJsonMap(audio?['realtime']);
    final nestedRealtimeEnabled = audioRealtime?['enabled'];
    if (nestedRealtimeEnabled is bool) {
      enableRealtimeCall ??= nestedRealtimeEnabled;
    }
    realtimeCallModel ??= _normalizeString(audioRealtime?['model']);
    realtimeCallVoice ??= _normalizeString(audioRealtime?['voice']);

    // Parse OAuth providers from top-level oauth.providers
    final oauth = _coerceJsonMap(json['oauth']);
    if (oauth != null) {
      final providers = _coerceJsonMap(oauth['providers']);
      if (providers != null) {
        oauthProviders = OAuthProviders.fromJson(providers);
      }
    }

    // `/api/config` reports the interpreter engine under `code`, next to the
    // sandbox engine, only to a signed-in account.
    final code = _coerceJsonMap(json['code']);
    codeInterpreterEngine ??= _normalizeString(code?['interpreter_engine']);
    codeExecutionEngine ??= _normalizeString(code?['engine']);

    // Parse auth features from top-level
    final ldapValue = json['enable_ldap'];
    if (ldapValue is bool) enableLdap = ldapValue;
    final loginFormValue = json['enable_login_form'];
    if (loginFormValue is bool) enableLoginForm = loginFormValue;
    final trustedHeaderValue = json['auth_trusted_header'];
    if (trustedHeaderValue is bool) authTrustedHeader = trustedHeaderValue;

    // As it was kept, or as the server says it.
    final embedRule = switch (json) {
      {'embed_rule': final String rule} => rule.trim(),
      {'ui': {'iframe_csp': final String? rule}} => rule?.trim() ?? '',
      {'ui': {'iframe_csp': _}} => unreadableEmbedRule,
      {'ui': final ui?} when ui is! Map => unreadableEmbedRule,
      _ => _hasNoEmbedRule(json, version) ? '' : null,
    };

    // Fallback to nested format for backwards compatibility
    final features = json['features'];
    if (features is Map<String, dynamic>) {
      final nestedValue = features['enable_websocket'];
      if (nestedValue is bool && enableWebsocket == null) {
        enableWebsocket = nestedValue;
      }
      final nestedWebSearch = features['enable_web_search'];
      if (nestedWebSearch is bool && enableWebSearch == null) {
        enableWebSearch = nestedWebSearch;
      }
      final nestedImageGeneration = features['enable_image_generation'];
      if (nestedImageGeneration is bool && enableImageGeneration == null) {
        enableImageGeneration = nestedImageGeneration;
      }
      final nestedDirectConnections = features['enable_direct_connections'];
      if (nestedDirectConnections is bool && enableDirectConnections == null) {
        enableDirectConnections = nestedDirectConnections;
      }
      final nestedDirectIntegrations = features['enable_direct_integrations'];
      if (nestedDirectIntegrations is bool &&
          enableDirectIntegrations == null) {
        enableDirectIntegrations = nestedDirectIntegrations;
      }
      final nestedMessageRating = features['enable_message_rating'];
      if (nestedMessageRating is bool && enableMessageRating == null) {
        enableMessageRating = nestedMessageRating;
      }
      final nestedUserWebhooks = features['enable_user_webhooks'];
      if (nestedUserWebhooks is bool && enableUserWebhooks == null) {
        enableUserWebhooks = nestedUserWebhooks;
      }
      final nestedCodeInterpreter = features['enable_code_interpreter'];
      if (nestedCodeInterpreter is bool && enableCodeInterpreter == null) {
        enableCodeInterpreter = nestedCodeInterpreter;
      }
      final nestedCodeExecution = features['enable_code_execution'];
      if (nestedCodeExecution is bool && enableCodeExecution == null) {
        enableCodeExecution = nestedCodeExecution;
      }
      final nestedAutomations = features['enable_automations'];
      if (nestedAutomations is bool && enableAutomations == null) {
        enableAutomations = nestedAutomations;
      }
      final nestedCalendar = features['enable_calendar'];
      if (nestedCalendar is bool && enableCalendar == null) {
        enableCalendar = nestedCalendar;
      }
      final nestedArtifacts = features['enable_artifacts'];
      if (nestedArtifacts is bool) enableArtifacts ??= nestedArtifacts;
      final nestedCompaction = features['enable_context_compaction'];
      if (nestedCompaction is bool && enableContextCompaction == null) {
        enableContextCompaction = nestedCompaction;
      }
      final nestedMemories = features['enable_memories'];
      if (nestedMemories is bool && enableMemories == null) {
        enableMemories = nestedMemories;
      }
      final nestedAudioIn = features['enable_audio_input'];
      if (nestedAudioIn is bool && enableAudioInput == null) {
        enableAudioInput = nestedAudioIn;
      }
      final nestedAudioOut = features['enable_audio_output'];
      if (nestedAudioOut is bool && enableAudioOutput == null) {
        enableAudioOutput = nestedAudioOut;
      }
      final nestedStt = features['stt_provider'];
      if (nestedStt is String && sttProvider == null) {
        sttProvider = nestedStt;
      }
      final nestedTts = features['tts_provider'];
      if (nestedTts is String && ttsProvider == null) {
        ttsProvider = nestedTts;
      }
      final nestedVoice = features['tts_voice'];
      if (nestedVoice is String && ttsVoice == null) {
        ttsVoice = nestedVoice;
      }
      final nestedSplitOn = features['tts_split_on'];
      if (nestedSplitOn is String && ttsSplitOn == null) {
        ttsSplitOn = nestedSplitOn;
      }
      final nestedVoices = features['tts_voices'];
      if (nestedVoices is List && ttsVoices.isEmpty) {
        ttsVoices = nestedVoices
            .whereType<Map>()
            .map(
              (voice) =>
                  BackendTtsVoice.fromJson(voice.cast<String, dynamic>()),
            )
            .where((voice) => voice.id.isNotEmpty || voice.name.isNotEmpty)
            .toList(growable: false);
      }
      final nestedLocale = features['default_stt_locale'];
      if (nestedLocale is String && defaultSttLocale == null) {
        defaultSttLocale = nestedLocale;
      }
      final nestedSample = features['audio_sample_rate'];
      if (nestedSample is int && audioSampleRate == null) {
        audioSampleRate = nestedSample;
      }
      final nestedFrame = features['audio_frame_size'];
      if (nestedFrame is int && audioFrameSize == null) {
        audioFrameSize = nestedFrame;
      }
      final nestedVad = features['vad_enabled'];
      if (nestedVad is bool && vadEnabled == null) {
        vadEnabled = nestedVad;
      }
      // Auth features in nested format
      final nestedLdap = features['enable_ldap'];
      if (nestedLdap is bool) enableLdap = nestedLdap;
      final nestedLoginForm = features['enable_login_form'];
      if (nestedLoginForm is bool) enableLoginForm = nestedLoginForm;
      final nestedTrustedHeader = features['auth_trusted_header'];
      if (nestedTrustedHeader is bool) authTrustedHeader = nestedTrustedHeader;
    }

    if (nestedTtsEngine != null) {
      enableAudioOutput ??= true;
    }
    if (nestedSttEngine != null) {
      enableAudioInput ??= true;
    }

    return BackendConfig(
      version: version,
      serverId: serverId,
      enableWebsocket: enableWebsocket,
      enableWebSearch: enableWebSearch,
      enableImageGeneration: enableImageGeneration,
      enableDirectConnections: enableDirectConnections,
      enableDirectIntegrations: enableDirectIntegrations,
      enableMessageRating: enableMessageRating,
      enableUserWebhooks: enableUserWebhooks,
      enableCodeInterpreter: enableCodeInterpreter,
      codeInterpreterEngine: codeInterpreterEngine,
      enableCodeExecution: enableCodeExecution,
      codeExecutionEngine: codeExecutionEngine,
      enableAutomations: enableAutomations,
      enableCalendar: enableCalendar,
      enableArtifacts: enableArtifacts,
      enableContextCompaction: enableContextCompaction,
      enableMemories: enableMemories,
      enableAudioInput: enableAudioInput,
      enableAudioOutput: enableAudioOutput,
      sttProvider: sttProvider,
      ttsProvider: ttsProvider,
      ttsVoice: ttsVoice,
      ttsSplitOn: ttsSplitOn,
      ttsVoices: ttsVoices,
      defaultSttLocale: defaultSttLocale,
      audioSampleRate: audioSampleRate,
      audioFrameSize: audioFrameSize,
      vadEnabled: vadEnabled,
      enableRealtimeCall: enableRealtimeCall,
      realtimeCallModel: realtimeCallModel,
      realtimeCallVoice: realtimeCallVoice,
      oauthProviders: oauthProviders,
      enableLdap: enableLdap,
      enableLoginForm: enableLoginForm,
      authTrustedHeader: authTrustedHeader,
      embedRule: embedRule,
    );
  }
}

Map<String, dynamic>? _coerceJsonMap(dynamic value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, entryValue) => MapEntry(key.toString(), entryValue));
  }
  return null;
}

String? _normalizeString(dynamic value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}
