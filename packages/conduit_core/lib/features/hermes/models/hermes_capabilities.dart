/// Parsed `/v1/capabilities` feature flags.
///
/// Existing management features are optimistic for compatibility with older
/// servers. Image and file input are fail-closed: the client only enables them
/// when the server advertises a compatible endpoint.
class HermesCapabilities {
  const HermesCapabilities({
    this.runApproval = true,
    this.skills = true,
    this.toolsets = true,
    this.jobs = true,
    this.jobsAdmin = true,
    this.sessions = true,
    this.inputImages = false,
    this.inputFiles = false,
    this.desktopUploads = false,
    this.desktopUploadsKnown = false,
    this.apiOwnsSessions = false,
  });

  final bool runApproval;
  final bool skills;
  final bool toolsets;

  /// Whether scheduled jobs are exposed at all (the list surface).
  final bool jobs;

  /// Whether jobs can be mutated (create/edit/pause/run/delete).
  ///
  /// The API server always advertises `jobs_admin: false`, a static flag that
  /// gates nothing: its `/api/jobs` writes work with the bearer key. Editing
  /// therefore follows [jobs]; the flag is ignored.
  final bool jobsAdmin;

  final bool sessions;

  /// Whether Conduit can send image content through Responses streaming.
  ///
  /// Hermes does not currently publish a separate vision flag, so this is
  /// inferred from its advertised Responses streaming API. It intentionally
  /// remains false when discovery is unavailable or ambiguous.
  final bool inputImages;

  /// Whether Conduit can send PDFs as Responses `input_file` parts.
  ///
  /// Hermes advertises Responses streaming, but its `/v1/responses` accepts
  /// only text and image parts and answers file parts with 400
  /// `unsupported_content_type`. No server advertises file input, so
  /// discovery never sets this.
  final bool inputFiles;

  /// Whether a Desktop Gateway stages uploads from this device
  /// (`file.attach` and `image.attach_bytes`, contract 2 and later):
  /// files and images sent with a message go to the gateway itself.
  final bool desktopUploads;

  /// Whether the gateway answered whether it stages uploads: without an
  /// answer (it could not be reached, discovery failed) a [desktopUploads]
  /// of false says nothing.
  final bool desktopUploadsKnown;

  /// Whether the API server may only add turns to sessions it owns (Hermes
  /// v0.22.1+, advertised as `features.run_unknown_resolution`). Sessions
  /// started from another Hermes surface are then read-only over REST.
  final bool apiOwnsSessions;

  /// The compatibility default used while loading or when discovery fails.
  static const HermesCapabilities enabledByDefault = HermesCapabilities();

  static const HermesCapabilities desktopCoreOnly = HermesCapabilities(
    skills: false,
    toolsets: false,
    jobs: false,
    jobsAdmin: false,
  );

  factory HermesCapabilities.fromJson(Map<String, dynamic> json) {
    final responsesInput = _resolveResponsesInput(json);
    final jobs = _resolve(json, const ['jobs', 'cron']);
    return HermesCapabilities(
      runApproval: _resolve(json, const [
        'run_approval_response',
        'approval_events',
        'run_approval',
        'runApproval',
      ]),
      skills: _resolve(json, const ['skills_api', 'skills']),
      toolsets: _resolve(json, const ['toolsets']),
      // Show the jobs surface unless explicitly disabled.
      jobs: jobs,
      jobsAdmin: jobs,
      sessions: _resolve(json, const [
        'session_resources',
        'sessions',
        'session_key_header',
      ]),
      inputImages: json['desktop_uploads'] == true || responsesInput,
      desktopUploads: json['desktop_uploads'] == true,
      desktopUploadsKnown:
          json['desktop_uploads'] == true ||
          json['desktop_uploads_known'] == true,
      apiOwnsSessions: _explicitTrue(json, 'run_unknown_resolution'),
    );
  }

  /// Looks for any of [names] as an explicit boolean in `features`/top-level,
  /// or as a present key under `endpoints`/`features`. Defaults to true.
  static bool _resolve(Map<String, dynamic> json, List<String> names) {
    final features = json['features'];
    final endpoints = json['endpoints'];
    for (final name in names) {
      if (json[name] is bool) return json[name] as bool;
      if (features is Map && features[name] is bool) {
        return features[name] as bool;
      }
      if (features is Map && features.containsKey(name)) {
        return true;
      }
      if (endpoints is Map && endpoints.containsKey(name)) return true;
    }
    return true;
  }

  static bool _explicitTrue(Map<String, dynamic> json, String name) {
    final features = json['features'];
    return json[name] == true || (features is Map && features[name] == true);
  }

  static bool _resolveResponsesInput(Map<String, dynamic> json) {
    final topLevelApi = json['responses_api'];
    final topLevelStreaming = json['responses_streaming'];
    final features = json['features'];
    final featureApi = features is Map ? features['responses_api'] : null;
    final featureStreaming = features is Map
        ? features['responses_streaming']
        : null;
    // Conflicting discovery data must fail closed. This also makes an explicit
    // false authoritative over a stale endpoint entry.
    if (topLevelApi == false ||
        topLevelStreaming == false ||
        featureApi == false ||
        featureStreaming == false) {
      return false;
    }
    if (topLevelStreaming == true || featureStreaming == true) return true;

    final endpoints = json['endpoints'];
    if (endpoints is! Map || !endpoints.containsKey('responses')) {
      return false;
    }

    final endpoint = endpoints['responses'];
    if (endpoint is String) {
      return _isResponsesPath(endpoint);
    }
    if (endpoint is! Map) return false;

    final method = endpoint['method'];
    if (method != null &&
        (method is! String || method.trim().toUpperCase() != 'POST')) {
      return false;
    }
    final path = endpoint['path'];
    return path is String && _isResponsesPath(path);
  }

  static bool _isResponsesPath(String path) {
    final normalized = path.trim().toLowerCase();
    return normalized == '/v1/responses' || normalized == '/responses';
  }
}
