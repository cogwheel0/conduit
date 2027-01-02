part of 'api_service.dart';

mixin _ModelsApi on _ApiServiceBase {
  // Models
  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.get(
      '/api/models',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );

    final rawModels = _rawModelList(response.data);
    // A sign-in proxy's page, say: not a server without models.
    if (rawModels == null) {
      throw const AnswerUnreadable('The answer holds no model list.');
    }
    final models = _modelsFrom(rawModels, includeHidden: true);
    if (models.isEmpty && rawModels.isNotEmpty) {
      throw const AnswerUnreadable('No model in the list can be read.');
    }
    return includeHidden
        ? models
        : models.where((model) => !model.isHidden).toList();
  }

  /// The models the server lists, hidden ones included, for the Admin
  /// Panel's model lists.
  Future<List<Model>> getServerModels({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final response = await _dio.get(
      '/api/models',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final rawModels = _rawModelList(response.data);
    if (rawModels == null) {
      throw const AnswerUnreadable('The answer holds no model list.');
    }
    return _modelsFrom(rawModels, includeHidden: true);
  }

  List<Model> _modelsFrom(
    List<dynamic> rawModels, {
    required bool includeHidden,
  }) {
    final models = <Model>[];
    var hiddenModelCount = 0;
    for (final raw in rawModels) {
      try {
        if (raw is String) {
          models.add(Model(id: raw, name: raw, supportsStreaming: true));
          continue;
        }
        if (raw is Map) {
          final normalized = raw.map(
            (key, value) => MapEntry(key.toString(), value),
          );
          final model = Model.fromJson(normalized);
          if (model.isHidden) {
            hiddenModelCount++;
          }
          if (model.isHidden && !includeHidden) {
            continue;
          }
          models.add(model);
          continue;
        }
        DebugLogger.warning(
          'models-entry-unknown',
          scope: 'api/models',
          data: {'type': raw.runtimeType},
        );
      } catch (error, stackTrace) {
        DebugLogger.error(
          'model-parse-failed',
          scope: 'api/models',
          error: error,
          stackTrace: stackTrace,
          data: {'type': raw.runtimeType},
        );
      }
    }

    DebugLogger.log(
      'models-count',
      scope: 'api/models',
      data: {'count': models.length, 'hidden': hiddenModelCount},
    );
    return models;
  }

  /// The list in a model-list response, or null when it holds none.
  ///
  /// Accepts `{"data": [...]}` (OpenAI), `{"models": [...]}` (some proxies),
  /// a bare list, and any of these sent as a JSON string.
  List<dynamic>? _rawModelList(dynamic payload) {
    if (payload is String) {
      try {
        payload = json.decode(payload);
      } catch (_) {}
    }

    final payloadMap = _coerceJsonMap(payload);
    final rawModels = payloadMap != null
        ? _asListOrNull(payloadMap['data']) ??
              _asListOrNull(payloadMap['models'])
        : _asListOrNull(payload);
    if (rawModels == null) {
      DebugLogger.error(
        'models-format',
        scope: 'api/models',
        data: {'type': payload.runtimeType},
      );
    }
    return rawModels;
  }

  /// The coding agents [terminalId], one of the server's own terminals,
  /// offers as models (Open WebUI 0.13.1 and later), named for the picker and
  /// tagged with [terminalName].
  ///
  /// [chatId] is the saved chat they would answer in: a terminal that keeps
  /// one workspace per chat lists the agents of that chat's workspace.
  /// [automationId] does the same for a scheduled task: the list then comes
  /// from the scheduled-task route (0.13.3 and later), which also takes the
  /// task's working folder as [cwd].
  Future<List<Model>> getTerminalAgentModels({
    required String terminalId,
    String? chatId,
    String? cwd,
    String? terminalName,
    bool forAutomation = false,
    String? automationId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final directory = cwd?.trim();
    final response = await _dio.get(
      forAutomation ? '/api/v1/automations/models' : '/api/models',
      queryParameters: {
        'terminal_id': terminalId,
        if (!forAutomation && chatId != null && chatId.isNotEmpty)
          'chat_id': chatId,
        if (directory != null && directory.isNotEmpty) 'cwd': directory,
        if (forAutomation && automationId != null && automationId.isNotEmpty)
          'automation_id': automationId,
      },
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final rawModels = _rawModelList(response.data) ?? const [];
    final agents = <Model>[];
    final seen = <String>{};
    for (final raw in rawModels) {
      if (raw is! Map) continue;
      try {
        final model = terminalAgentModelFromJson(
          raw.map((key, value) => MapEntry(key.toString(), value)),
          terminalName: terminalName,
        );
        // Every other model in the list is the account's ordinary one.
        if (model == null || model.isHidden) continue;
        if (terminalAgentTerminalId(model) != terminalId) continue;
        if (seen.add(model.id)) agents.add(model);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'agent-model-parse-failed',
          scope: 'api/models',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    DebugLogger.log(
      'agent-models-count',
      scope: 'api/models',
      data: {'count': agents.length, 'automation': forAutomation},
    );
    return agents;
  }

  /// The default model of the account's Open WebUI settings, else the
  /// server's.
  ///
  /// [listed] are the models the account can use, where they were just read;
  /// without them the server is asked, once. Throws [DefaultModelUnread] where
  /// one of the two could not be read.
  Future<String?> getDefaultModel({List<Model>? listed}) async {
    late final usable = listed == null
        ? getModels()
        : Future<List<Model>>.value(listed);
    var settingsRead = true;
    try {
      final settings = ServerUserSettings.fromJson(await getUserSettings());
      final defaultModel = settings.defaultModelId;
      if (defaultModel != null) {
        DebugLogger.log(
          'default-model',
          scope: 'api/user-settings',
          data: {'id': defaultModel, 'source': 'user-settings'},
        );
        return defaultModel;
      }
    } catch (e) {
      settingsRead = false;
      DebugLogger.error(
        'default-model-error',
        scope: 'api/user-settings',
        error: e,
      );
    }

    String? named;
    try {
      final response = await _sharedGet('/api/config');
      final config = _requireResponseMap(response.data, '/api/config');
      var defaultModels = _coerceConfigStringList(config['default_models']);
      // Open WebUI 0.13.5 sends a group's defaults without checking the
      // account can use them, with the site's own as a fallback.
      if (config.containsKey('fallback_default_models')) {
        defaultModels = _usableModelIds([
          ...defaultModels,
          ..._coerceConfigStringList(config['fallback_default_models']),
        ], await usable);
      }
      named = defaultModels.firstOrNull;
    } catch (e) {
      DebugLogger.error(
        'default-model-config-error',
        scope: 'api/user-settings',
        error: e,
      );
      throw const DefaultModelUnread();
    }
    if (!settingsRead) throw DefaultModelUnread(serverDefault: named);
    if (named != null) {
      DebugLogger.log(
        'default-model',
        scope: 'api/user-settings',
        data: {'id': named, 'source': 'server-config'},
      );
      return named;
    }

    DebugLogger.log('default-model-fallback', scope: 'api/user-settings');
    return _getFirstAvailableModelId(usable);
  }

  /// [ids] the account can use, in order.
  List<String> _usableModelIds(List<String> ids, List<Model> models) {
    final usable = {for (final model in models) model.id};
    return [
      for (final id in ids)
        if (usable.contains(id)) id,
    ];
  }

  // Get detailed model information
  Future<Map<String, dynamic>?> getModelDetails(String modelId) async {
    try {
      final response = await _dio.get(
        '/api/v1/models/model',
        queryParameters: {'id': modelId},
      );

      if (response.statusCode == 200 && response.data != null) {
        final modelData = response.data as Map<String, dynamic>;
        DebugLogger.log('details', scope: 'api/models', data: {'id': modelId});
        return modelData;
      }
    } catch (e) {
      _traceApi('Failed to get model details for $modelId: $e');
    }
    return null;
  }

  /// [modelId]'s record, or null when the server answers that it has none
  /// (a 404), as for a base model. Throws when it could not be read, which
  /// [getModelDetails] answers as none.
  Future<Map<String, dynamic>?> getModelRecord(String modelId) async {
    try {
      final response = await _dio.get(
        '/api/v1/models/model',
        queryParameters: {'id': modelId},
      );
      return switch (response.data) {
        final Map<String, dynamic> record => record,
        _ => throw const FormatException('not a model record'),
      };
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> updateModel(Map<String, dynamic> model) async {
    final payload = <String, dynamic>{
      'id': model['id'],
      'base_model_id': model['base_model_id'],
      'name': model['name'],
      'meta': _coerceJsonMap(model['meta']) ?? <String, dynamic>{},
      'params': _coerceJsonMap(model['params']) ?? <String, dynamic>{},
      'access_grants': model['access_grants'],
      'is_active': model['is_active'],
    };
    payload.removeWhere((_, value) => value == null);

    final response = await _dio.post(
      '/api/v1/models/model/update',
      data: payload,
    );
    final data = response.data;
    return data is Map<String, dynamic> ? data : null;
  }

  Future<Map<String, dynamic>?> updateModelSystemPrompt(
    String modelId,
    String? systemPrompt,
  ) async {
    final model = await getModelDetails(modelId);
    if (model == null) {
      throw StateError('Model "$modelId" has no editable server record.');
    }

    final params = _coerceJsonMap(model['params']) ?? <String, dynamic>{};
    final trimmed = systemPrompt?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      params.remove('system');
    } else {
      params['system'] = trimmed;
    }

    final updated = await updateModel({...model, 'params': params});
    if (updated == null) {
      throw StateError('Model "$modelId" update returned no server record.');
    }
    return updated;
  }

  Future<WorkspacePagedResponse<WorkspaceModelSummary>> getWorkspaceModels({
    String? query,
    String? viewOption,
    String? tag,
    String? orderBy,
    String? direction,
    int page = 1,
  }) async {
    final response = await _dio.get(
      '/api/v1/models/list',
      queryParameters: _workspaceListQuery(
        query: query,
        viewOption: viewOption,
        tag: tag,
        orderBy: orderBy,
        direction: direction,
        page: page,
      ),
    );
    return WorkspacePagedResponse.fromJson(
      response.data,
      WorkspaceModelSummary.fromJson,
    );
  }

  Future<WorkspaceModelDetail?> getWorkspaceModel(String id) async {
    final response = await _dio.get(
      '/api/v1/models/model',
      queryParameters: {'id': id},
    );
    return response.data is Map
        ? WorkspaceModelSummary.fromJson(
            Map<String, dynamic>.from(response.data as Map),
          )
        : null;
  }

  Future<WorkspaceModelDetail?> createWorkspaceModel(
    WorkspaceModelForm form,
  ) async {
    final response = await _dio.post(
      '/api/v1/models/create',
      data: form.toJson(),
    );
    return response.data is Map
        ? WorkspaceModelSummary.fromJson(
            workspaceWritten(response.data as Map),
          )
        : null;
  }

  Future<WorkspaceModelDetail?> updateWorkspaceModel(
    WorkspaceModelForm form,
  ) async {
    final response = await _dio.post(
      '/api/v1/models/model/update',
      data: form.toJson(),
    );
    return response.data is Map
        ? WorkspaceModelSummary.fromJson(
            workspaceWritten(response.data as Map),
          )
        : null;
  }

  Future<WorkspaceModelDetail?> updateWorkspaceModelAccess(
    String id,
    String name,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    final response = await _dio.post(
      '/api/v1/models/model/access/update',
      data: {
        'id': id,
        'name': name,
        'access_grants': workspaceGrantInputs(grants),
      },
    );
    // Any other answer is a proxy's: what became of the change is not known.
    return WorkspaceModelSummary.fromJson(
      workspaceWritten(
        _requireResponseMap(response.data, 'updateWorkspaceModelAccess'),
      ),
    );
  }

  Future<List<WorkspaceModelDetail>> exportWorkspaceModels() async {
    final response = await _dio.get('/api/v1/models/export');
    return workspaceJsonList(response.data)
        .map(WorkspaceModelSummary.fromJson)
        .toList(growable: false);
  }

  Future<bool> importWorkspaceModels(List<Map<String, dynamic>> models) async {
    final response = await _dio.post(
      '/api/v1/models/import',
      data: {'models': models},
    );
    return response.data == true;
  }

  Future<List<WorkspaceModelDetail>> syncWorkspaceModels() async {
    final response = await _dio.post('/api/v1/models/sync');
    return workspaceJsonList(response.data)
        .map(workspaceWritten)
        .map(WorkspaceModelSummary.fromJson)
        .toList(growable: false);
  }

  /// Base models an admin composes custom workspace models from. Open WebUI
  /// serves these at `/api/v1/models/base` (the raw connections/pipelines,
  /// distinct from the user-facing `/models/list`), and refuses it with a 401
  /// to everybody else: see [getUsableBaseModels].
  Future<List<WorkspaceModelSummary>> getWorkspaceBaseModels() async {
    final response = await _dio.get('/api/v1/models/base');
    return workspaceJsonList(response.data)
        .map(WorkspaceModelSummary.fromJson)
        .toList(growable: false);
  }

  /// Base models for an account that is no admin: of the models it may use,
  /// those the model editor of Open WebUI's web page offers. The hidden ones
  /// only with [includeHidden], the right `workspace.models_hidden`.
  Future<List<WorkspaceModelSummary>> getUsableBaseModels({
    required bool includeHidden,
  }) async {
    final response = await _dio.get('/api/models');
    final rawModels = _rawModelList(response.data);
    if (rawModels == null) {
      throw const AnswerUnreadable('The answer holds no model list.');
    }
    bool offered(Map<String, dynamic> model) =>
        !workspaceBool(model['preset']) &&
        // Arena models until 0.13, routers since; an agent's machine.
        !const {
          'arena',
          'router',
          'machine',
          'terminal',
        }.contains(model['owned_by']) &&
        // Of the user's own connections, which no shared model can use.
        !workspaceBool(model['direct']) &&
        model['owner_id'] == null &&
        (includeHidden ||
            !workspaceBool(
              workspaceJsonMap(
                workspaceJsonMap(model['info'])['meta'],
              )['hidden'],
            ));
    return workspaceJsonList(rawModels)
        .where(offered)
        .map(WorkspaceModelSummary.fromJson)
        .toList(growable: false);
  }

  /// Fetches a model's profile image bytes from the dedicated
  /// `/api/v1/models/model/profile/image` endpoint. Returns null when the
  /// server has no stored image (or serves a redirect to a remote URL).
  Future<List<int>?> getWorkspaceModelProfileImage(String id) async {
    try {
      final response = await _dio.get<List<int>>(
        '/api/v1/models/model/profile/image',
        queryParameters: {'id': id},
        options: Options(
          responseType: ResponseType.bytes,
          followRedirects: false,
          validateStatus: (status) => status != null && status < 400,
          extra: const {_redirectIsAnswerKey: true},
        ),
      );
      final data = response.data;
      return data == null || data.isEmpty ? null : data;
    } on DioException {
      return null;
    }
  }

  /// A model's profile image for a host that holds no credential of its
  /// own (the desktop's window): what [getWorkspaceModelProfileImage]
  /// serves, else, when the model's [imageUrl] is an address on this server
  /// (which the endpoint answers with a redirect), the picture there,
  /// fetched with the account's credential. Null when neither has one, and
  /// never a fetch from another site.
  Future<List<int>?> getWorkspaceModelAvatar(
    String id, {
    String? imageUrl,
  }) async {
    final kept = await getWorkspaceModelProfileImage(id);
    if (kept != null) {
      return kept.length > maxWorkspaceModelAvatarBytes ? null : kept;
    }
    final url = imageUrl?.trim() ?? '';
    if (workspaceModelAvatarSource(url, serverBaseUrl: serverConfig.url) !=
            WorkspaceModelAvatarSource.server ||
        !url.toLowerCase().startsWith('http')) {
      return null;
    }
    // Called off as soon as the picture passes the limit: leaving the read
    // alone does not stop the download underneath.
    final download = CancelToken();
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: download,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (status) => status != null && status < 300,
          // A redirect here is the server's answer (no picture of its own),
          // not a proxy turning the request away.
          extra: const {_redirectIsAnswerKey: true},
        ),
      );
      final body = response.data;
      if (body == null) return null;
      final data = <int>[];
      await for (final chunk in body.stream) {
        data.addAll(chunk);
        if (data.length > maxWorkspaceModelAvatarBytes) {
          download.cancel('avatar too large');
          return null;
        }
      }
      return data.isEmpty ? null : data;
    } catch (_) {
      // A refusal, or a download that broke off midway (the body's own
      // socket or HTTP error, which Dio passes on as it is): no picture.
      if (!download.isCancelled) download.cancel('avatar failed');
      return null;
    }
  }

  /// The largest profile image [getWorkspaceModelAvatar] hands over.
  static const int maxWorkspaceModelAvatarBytes = 10 * 1024 * 1024;

  Future<WorkspaceModelDetail?> toggleWorkspaceModel(String id) async {
    final response = await _dio.post(
      '/api/v1/models/model/toggle',
      queryParameters: {'id': id},
    );
    return response.data is Map
        ? WorkspaceModelSummary.fromJson(
            workspaceWritten(response.data as Map),
          )
        : null;
  }

  Future<bool> deleteWorkspaceModel(String id) async {
    final response = await _dio.post(
      '/api/v1/models/model/delete',
      data: {'id': id},
    );
    return response.data == true;
  }
}

/// Which model is the account's default could not be read.
final class DefaultModelUnread implements Exception {
  const DefaultModelUnread({this.serverDefault});

  /// What the server names, where only the account's own settings are unread: it
  /// may have a default of its own, which comes first.
  final String? serverDefault;

  @override
  String toString() => 'DefaultModelUnread';
}
