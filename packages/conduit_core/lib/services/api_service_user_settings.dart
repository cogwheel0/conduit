part of 'api_service.dart';

mixin _UserSettingsApi on _ApiServiceBase {
  /// Runs a user-settings mutation after every mutation already submitted to
  /// this API service.
  ///
  /// Open WebUI replaces the complete settings document on update, so every
  /// read-modify-write sequence must share this boundary to avoid committing
  /// an older snapshot over another feature's change. A failed operation is
  /// still removed from the tail so it cannot poison later mutations.
  Future<T> serializeUserSettingsMutation<T>(Future<T> Function() operation) {
    final owner = userSettingsOwner?.call();
    // One runs at a time, so what it saves is its own owner's.
    final result = _userSettingsMutationQueue.then<T>((_) async {
      _userSettingsMutationOwner = owner;
      try {
        return await operation();
      } finally {
        _userSettingsMutationOwner = null;
      }
    });
    _userSettingsMutationQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  // User Settings
  Future<Response<dynamic>> _postUserSettings(
    Map<String, dynamic> settings, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final saved = onUserSettingsSave?.call(
      authSnapshot,
      _userSettingsMutationOwner,
    );
    try {
      return await _dio.post<dynamic>(
        '/api/v1/users/user/settings/update',
        data: settings,
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } finally {
      saved?.call();
    }
  }

  /// Told as a read of the account's settings begins, with who asks; what it
  /// returns is given the settings in effect once they are read.
  void Function(Map<String, dynamic> settings)? Function(
    ApiAuthSnapshot? sender,
  )?
  onUserSettingsRead;

  /// Whose settings a change asked for now is of, for [onUserSettingsSave].
  Object? Function()? userSettingsOwner;
  Object? _userSettingsMutationOwner;

  /// Told as a save of them begins, with who sends it and whose change it is;
  /// what it returns is called as it ends, however it went.
  void Function()? Function(ApiAuthSnapshot? sender, Object? owner)?
  onUserSettingsSave;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Fetching user settings');
    final read = onUserSettingsRead?.call(authSnapshot);
    final settings = _settingsIn(
      await _dio.get(
        '/api/v1/users/user/settings',
        options: _withAuthSnapshot(
          Options(responseDecoder: _notingItsBody),
          authSnapshot,
        ),
      ),
    );
    read?.call(settings);
    return settings;
  }

  static const _hadBody = 'userSettingsHadBody';

  /// Decodes as Dio does, which gives null for an empty body as for `null`.
  static String _notingItsBody(
    List<int> bytes,
    RequestOptions options,
    ResponseBody body,
  ) {
    options.extra[_hadBody] = bytes.isNotEmpty;
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// The account's settings in [response], which must be the server's own
  /// document: a proxy may give its error with a 200 ([ApiErrorInterceptor]),
  /// or an empty answer.
  static Map<String, dynamic> _settingsIn(Response<dynamic> response) {
    final data = response.data;
    if (response.statusCode == 200 && response.extra['apiError'] == null) {
      // Its document has `ui` always; a gateway's error in JSON does not.
      if (data is Map<String, dynamic> && data.containsKey('ui')) return data;
      // Open WebUI answers null for an account that has saved nothing yet.
      if (data == null && response.requestOptions.extra[_hadBody] == true) {
        return <String, dynamic>{};
      }
    }
    // Anything else, such as a proxy's page, is not the account's settings,
    // and read as none it would pass for the account's choices.
    throw DioException.badResponse(
      statusCode: response.statusCode ?? 200,
      requestOptions: response.requestOptions,
      response: response,
    );
  }

  /// The account's own settings, without the server's Interface defaults
  /// that Open WebUI 0.13 merges into `ui` otherwise (`raw=true`, as its web
  /// client reads them before a save; an older server, which merges
  /// nothing, ignores it). What a save starts from, so those defaults are
  /// never written back as the account's choices, and one that is not the
  /// server's own never takes the place of what is stored.
  Future<Map<String, dynamic>> getRawUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Fetching raw user settings');
    return _settingsIn(
      await _dio.get(
        '/api/v1/users/user/settings',
        queryParameters: const <String, dynamic>{'raw': 'true'},
        options: _withAuthSnapshot(
          Options(responseDecoder: _notingItsBody),
          authSnapshot,
        ),
      ),
    );
  }

  /// Saves [settings], made by editing [edited] (the settings as
  /// [getUserSettings] read them, the server's Interface defaults merged
  /// in), as a change to the account's own: only the `ui` keys the edit
  /// touched are written, so none of the defaults that read filled in is
  /// stored as the account's choice. Call it inside
  /// [serializeUserSettingsMutation], after that read.
  Future<void> updateUserSettings(
    Map<String, dynamic> settings, {
    required Map<String, dynamic> edited,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final own = await getRawUserSettings(authSnapshot: authSnapshot);
    _traceApi('Updating user settings');
    await _postUserSettings(
      _ownSettingsWithChange(own: own, inEffect: edited, changed: settings),
      authSnapshot: authSnapshot,
    );
  }

  /// [own] (the account's raw settings) with `ui.params` set to what an edit
  /// of the default parameters starts from: the account's own, else the
  /// legacy root `params` while those are the ones in effect. When the
  /// server's defaults hold `ui.params`, those are in effect instead, and
  /// the edit starts empty so that they stay inherited.
  Future<Map<String, dynamic>> _withParamsToEdit(
    Map<String, dynamic> own,
    ApiAuthSnapshot? authSnapshot,
  ) async {
    final ui = _coerceJsonMap(own['ui']) ?? <String, dynamic>{};
    if (_coerceJsonMap(ui['params']) != null ||
        _coerceJsonMap(own['params']) == null) {
      return own;
    }
    final inEffect = await getUserSettings(authSnapshot: authSnapshot);
    if (_coerceJsonMap(_coerceJsonMap(inEffect['ui'])?['params']) == null) {
      return own;
    }
    return {
      ...own,
      'ui': {...ui, 'params': <String, dynamic>{}},
    };
  }

  /// The settings in effect after a write: the response holds only the
  /// account's own, so they are read again with the server's Interface
  /// defaults filling what the account has not set. Null when that read
  /// fails: the write went through, and the account's own settings must not
  /// pass for the ones in effect.
  Future<Map<String, dynamic>?> _settingsInEffectAfterWrite(
    ApiAuthSnapshot? authSnapshot,
  ) async {
    try {
      return await getUserSettings(authSnapshot: authSnapshot);
    } on DioException {
      return null;
    }
  }

  ServerUserSettings? _serverUserSettingsOrNull(Map<String, dynamic>? data) =>
      data == null
      ? null
      : ServerUserSettings.fromJson(
          data,
          memoryDefault: _memoryDefault ?? false,
        );

  /// The settings Settings shows. It can load before the config read each
  /// client starts with has answered, so it reads the server's memory
  /// default itself when the account has no Memory setting and the client
  /// does not hold one yet.
  Future<ServerUserSettings> getServerUserSettingsModel() async {
    final data = await getUserSettings();
    if (memorySettingIn(data) == null) await _readMemoryDefaultIfUnknown();
    return _serverUserSettingsOrNull(data)!;
  }

  /// Each of these writes returns the settings in effect after it, or null
  /// when it was saved but they could not be read back.
  Future<ServerUserSettings?> updateUserSystemPrompt(String? systemPrompt) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      final trimmed = normalizeServerSettingText(systemPrompt);

      if (trimmed == null || trimmed.isEmpty) {
        // Open WebUI >= 0.11.4 patches `ui` per key: an omitted key keeps its
        // old value and only an explicit null resets it. Older servers store
        // the null literally, which the reader already treats as unset.
        ui['system'] = null;
      } else {
        ui['system'] = trimmed;
      }

      settings.remove('system');
      settings['ui'] = ui;
      _traceApi('Updating user system prompt');
      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _serverUserSettingsOrNull(
        await _settingsInEffectAfterWrite(authSnapshot),
      );
    });
  }

  Future<ServerUserSettings?> updateUserReasoningEffort(String? effort) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final params = _coerceJsonMap(settings['params']) ?? <String, dynamic>{};
      final trimmed = normalizeServerSettingText(effort);

      if (trimmed == null) {
        params.remove('reasoning_effort');
      } else {
        params['reasoning_effort'] = trimmed;
      }

      // OpenWebUI shallow-merges the top-level settings object. Posting no
      // `params` key would therefore preserve the previous nested map.
      settings['params'] = params;
      _traceApi('Updating user reasoning effort');
      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _serverUserSettingsOrNull(
        await _settingsInEffectAfterWrite(authSnapshot),
      );
    });
  }

  Future<ServerUserSettings?> updateUserMemoryEnabled(bool enabled) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      ui['memory'] = enabled;
      settings['ui'] = ui;

      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _serverUserSettingsOrNull(
        await _settingsInEffectAfterWrite(authSnapshot),
      );
    });
  }

  /// Persists the notification preferences that Open WebUI stores server-side,
  /// under `ui` where its web client reads and writes them (and where Open
  /// WebUI 0.13.1 checks whether to notify a Tether desktop). Only non-null
  /// values are written so callers can update a subset.
  Future<ServerUserSettings?> updateUserNotificationSettings({
    bool? notificationEnabled,
    bool? notificationSound,
    bool? notificationSoundAlways,
  }) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      if (notificationEnabled != null) {
        ui['notificationEnabled'] = notificationEnabled;
      }
      if (notificationSound != null) {
        ui['notificationSound'] = notificationSound;
      }
      if (notificationSoundAlways != null) {
        ui['notificationSoundAlways'] = notificationSoundAlways;
      }
      settings['ui'] = ui;

      _traceApi('Updating user notification settings');
      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _serverUserSettingsOrNull(
        await _settingsInEffectAfterWrite(authSnapshot),
      );
    });
  }

  /// Writes [change] into the account's Interface settings, under `ui` where
  /// the web client keeps them, and returns them as the server then has
  /// them, with [serverDefaults] filling what the account has not set.
  ///
  /// [authSnapshot] is the account the change was asked under, captured
  /// before any wait; a write for an account no longer signed in is
  /// refused.
  Future<InterfaceSettings> updateUserInterfaceSettings(
    InterfaceSettingsChange change, {
    Map<String, dynamic>? serverDefaults,
    ApiAuthSnapshot? authSnapshot,
  }) {
    authSnapshot ??= captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      // The account's own values, as the web client reads them before a
      // save: the server's defaults merged in would be written back as the
      // account's choices.
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      settings['ui'] = change.applyTo(ui);
      _traceApi('Updating user interface settings');
      final response = await _postUserSettings(
        settings,
        authSnapshot: authSnapshot,
      );
      return InterfaceSettings.fromUserSettings(
        _coerceResponseMap(response.data) ?? settings,
        serverDefaults: serverDefaults,
      );
    });
  }

  /// Edits the account's default parameters for every chat (`ui.params`,
  /// which the web client's Advanced Parameters edit and every turn sends
  /// under its chat's own): [set] keys are written, [remove] keys go back to
  /// the model's default. Keys neither names, the model controls among
  /// them, stay as stored. Returns the settings document then in effect,
  /// or null when it was saved but could not be read back.
  Future<Map<String, dynamic>?> updateUserDefaultParams({
    Map<String, dynamic> set = const <String, dynamic>{},
    List<String> remove = const <String>[],
  }) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await _withParamsToEdit(
          await getRawUserSettings(authSnapshot: authSnapshot),
          authSnapshot,
        ),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      // The defaults as they apply now, as the reader resolves them
      // (`openWebUiGlobalParamsFromSettings`): an object in `ui.params` (an
      // empty one included), else the legacy root `params`, which stays.
      final params = <String, dynamic>{
        ...?(_coerceJsonMap(ui['params']) ?? _coerceJsonMap(settings['params'])),
        ...set,
      };
      for (final key in remove) {
        params.remove(key);
      }
      ui['params'] = params;
      settings['ui'] = ui;
      _traceApi('Updating user default params');
      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _settingsInEffectAfterWrite(authSnapshot);
    });
  }

  /// The server's Interface defaults for every user and its limit on
  /// attached pictures, from `/api/config`; none when it cannot be read.
  Future<ServerInterfaceDefaults> getServerInterfaceDefaults() async =>
      ServerInterfaceDefaults.fromConfig(await _loadPromptSuggestionConfig());

  /// Applies [edit] to the personal connection list [kind] and saves it under
  /// `ui`, where Open WebUI's own settings screen keeps it.
  ///
  /// The edit runs against the latest server copy inside the shared mutation
  /// queue, so it cannot overwrite a concurrent change to any other setting.
  /// [authSnapshot] is taken before queueing when the caller passes none: a
  /// write that waits behind other mutations still belongs to the account that
  /// asked for it, and is refused if that account has since changed. The
  /// returned lists come from the server's response, and a response that does
  /// not hold the written list throws [PersonalConnectionsWriteRejected].
  Future<PersonalConnectionsWrite> editPersonalConnections(
    PersonalConnectionKind kind,
    PersonalConnectionEdit edit, {
    ApiAuthSnapshot? authSnapshot,
  }) {
    final snapshot = authSnapshot ?? captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      // The edit applies to the list as it is in effect, a server default
      // included, as the web client's editor shows it; the rest of the
      // write starts from the account's own settings.
      final before = effectivePersonalServerList(
        await getUserSettings(authSnapshot: snapshot),
        kind.settingsKey,
      );
      final result = edit.apply(kind, before);

      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: snapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      ui[kind.settingsKey] = result.list;
      settings['ui'] = ui;
      _traceApi('Updating personal ${kind.name} connections');
      final response = await _postUserSettings(
        settings,
        authSnapshot: snapshot,
      );
      // Whether the server kept the edit is decided by what it stored, its
      // answer; the read after it can already hold another client's change.
      final stored = _coerceResponseMap(response.data);
      final canonical = await _settingsInEffectAfterWrite(snapshot);
      final after = effectivePersonalServerList(
        stored ?? canonical ?? await getUserSettings(authSnapshot: snapshot),
        kind.settingsKey,
      );
      if (!const DeepCollectionEquality().equals(after, result.list)) {
        throw PersonalConnectionsWriteRejected(kind);
      }
      return PersonalConnectionsWrite(
        kind: kind,
        before: before,
        after: after,
        indexMap: result.indexMap,
        entryIndex: result.entryIndex,
        settings: canonical,
      );
    });
  }

  Future<ServerUserSettings?> updateUserPinnedModels(List<String> modelIds) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = _deepCloneJsonMap(
        await getRawUserSettings(authSnapshot: authSnapshot),
      );
      final ui = _coerceJsonMap(settings['ui']) ?? <String, dynamic>{};
      ui['pinnedModels'] = SettingsService.sanitizePinnedModels(modelIds);
      settings['ui'] = ui;

      await _postUserSettings(settings, authSnapshot: authSnapshot);
      return _serverUserSettingsOrNull(
        await _settingsInEffectAfterWrite(authSnapshot),
      );
    });
  }

  /// Saves the user's pick for [modelId]'s [controlKey] (null to clear it)
  /// where the web client keeps it, `ui.params.model_controls`, and returns
  /// every pick then in effect, or null when it was saved but they could
  /// not be read back.
  Future<ModelControlChoices?> updateUserModelControlChoice({
    required String modelId,
    required String controlKey,
    required String? value,
  }) {
    final authSnapshot = captureAuthSnapshot();
    return serializeUserSettingsMutation(() async {
      final settings = settingsWithModelControlChoice(
        _deepCloneJsonMap(
          await _withParamsToEdit(
            await getRawUserSettings(authSnapshot: authSnapshot),
            authSnapshot,
          ),
        ),
        modelId: modelId,
        controlKey: controlKey,
        value: value,
      );
      await _postUserSettings(settings, authSnapshot: authSnapshot);
      final inEffect = await _settingsInEffectAfterWrite(authSnapshot);
      return inEffect == null
          ? null
          : modelControlChoicesFromSettings(inEffect);
    });
  }

  // Memory & Notes
  Future<List<ServerMemory>> getMemories({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Fetching memories');
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '/api/v1/memories/',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) {
        throw const ServerMemoriesOffException();
      }
      rethrow;
    }
    final data = response.data;
    if (data is List) {
      return data
          .whereType<Map>()
          .map((entry) => ServerMemory.fromJson(entry.cast<String, dynamic>()))
          .toList(growable: false);
    }
    return const <ServerMemory>[];
  }

  /// Creates a memory. Open WebUI defaults an omitted type to `context`, so a
  /// personal entry states [type] explicitly (`user`, as the web client does).
  /// [path] is sent only when non-empty.
  Future<ServerMemory> createMemory({
    required String content,
    String type = ServerMemory.userType,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Creating memory');
    final trimmedPath = path?.trim();
    final response = await _dio.post(
      '/api/v1/memories/add',
      data: {
        'content': content,
        'type': type,
        if (trimmedPath != null && trimmedPath.isNotEmpty) 'path': trimmedPath,
      },
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final data = _coerceResponseMap(response.data);
    if (data == null) {
      throw StateError('Unexpected memory create response type.');
    }
    return ServerMemory.fromJson(data);
  }

  /// Updates a memory. The server keeps whatever it already stores for a field
  /// that is omitted, so a content-only edit leaves the original type and path
  /// untouched. Pass [type] or [path] only to change them; an empty [path]
  /// clears it.
  Future<ServerMemory> updateMemory({
    required String memoryId,
    required String content,
    String? type,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Updating memory');
    final response = await _dio.post(
      '/api/v1/memories/$memoryId/update',
      data: {'content': content, 'type': ?type, 'path': ?path?.trim()},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final data = _coerceResponseMap(response.data);
    if (data == null) {
      throw StateError('Unexpected memory update response type.');
    }
    return ServerMemory.fromJson(data);
  }

  Future<void> deleteMemory(
    String memoryId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Deleting memory');
    await _dio.delete(
      '/api/v1/memories/$memoryId',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  Future<void> clearAllMemories({ApiAuthSnapshot? authSnapshot}) async {
    _traceApi('Clearing all memories');
    await _dio.delete(
      '/api/v1/memories/delete/user',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  /// [changed], made to the settings [inEffect] (the server's Interface
  /// defaults merged into `ui`), as a change to the account's [own] settings:
  /// the `ui` keys whose value [changed] gives differently are written over
  /// [own]'s, one it dropped is reset, and every other key stays as the
  /// account has it. Root keys, which the server never merges, are [changed]'s.
  ///
  /// When nothing is merged in (an older server, or no defaults), this is
  /// [changed] itself, a dropped key sent as null (which a server before
  /// Open WebUI 0.11.4 stores as it is, and readers take as unset).
  Map<String, dynamic> _ownSettingsWithChange({
    required Map<String, dynamic> own,
    required Map<String, dynamic> inEffect,
    required Map<String, dynamic> changed,
  }) {
    final result = _deepCloneJsonMap(changed);
    final changedUi = _coerceJsonMap(changed['ui']);
    if (changedUi == null) return result;
    final inEffectUi =
        _coerceJsonMap(inEffect['ui']) ?? const <String, dynamic>{};
    final ui = _deepCloneJsonMap(
      _coerceJsonMap(own['ui']) ?? <String, dynamic>{},
    );
    // A dropped key is sent as null: Open WebUI patches `ui` key by key and
    // keeps one left out, and resets one sent as null.
    for (final key in inEffectUi.keys) {
      if (!changedUi.containsKey(key) && ui.containsKey(key)) ui[key] = null;
    }
    changedUi.forEach((key, value) {
      if (!inEffectUi.containsKey(key) ||
          !const DeepCollectionEquality().equals(value, inEffectUi[key])) {
        ui[key] = normalizeJsonLikeValue(value);
      }
    });
    result['ui'] = ui;
    return result;
  }
}
