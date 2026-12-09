part of 'api_service.dart';

/// Open WebUI's admin config (`/api/v1/auths/admin/config`) and models
/// config (`/api/v1/configs/models`), for the admin panel's settings.
///
/// The server keeps no version of either and replaces every field of its
/// form on a save, so a caller builds each save from a read made just before it
/// (`openWebUiAdminConfigBody`). Writes go through the user calls' change
/// path: bound to the asking account's credentials, their outcome by
/// `openWebUiChangeOutcome`, never retried, no value logged.
mixin _AdminSettingsApi on _ApiServiceBase, _AdminUsersApi {
  static const String _path = '/api/v1/auths/admin/config';
  static const String _modelsPath = '/api/v1/configs/models';

  /// The admin config as stored, every field of the server's form.
  Future<Map<String, Object?>> getAdminConfig({
    required ApiAuthSnapshot authSnapshot,
  }) => _readConfig(_path, 'admin-config', authSnapshot);

  /// Saves [config], a whole admin config. Its answer is not read: the
  /// caller reads the config again to tell what was stored.
  Future<void> saveAdminConfig(
    Map<String, Object?> config, {
    required ApiAuthSnapshot authSnapshot,
  }) => _writeConfig(_path, 'admin-config', config, authSnapshot);

  /// The models config as stored: the default and pinned models
  /// (comma-joined), the model order, and the defaults' metadata and
  /// params. Never `/api/config`, whose default models are already
  /// resolved for the reader's groups.
  Future<Map<String, Object?>> getModelsConfig({
    required ApiAuthSnapshot authSnapshot,
  }) => _readConfig(_modelsPath, 'models-config', authSnapshot);

  /// Saves [config], a whole models config (the server writes every key of
  /// its form). Its answer is not read.
  Future<void> saveModelsConfig(
    Map<String, Object?> config, {
    required ApiAuthSnapshot authSnapshot,
  }) => _writeConfig(_modelsPath, 'models-config', config, authSnapshot);

  Future<Map<String, Object?>> _readConfig(
    String path,
    String tag,
    ApiAuthSnapshot authSnapshot,
  ) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        path,
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError(tag, e, authSnapshot, changes: false);
    }
    final body = response.data;
    if (body is! Map) {
      throw _adminFailure(tag, OpenWebUiAdminFailure.unreachable, 200);
    }
    return Map<String, Object?>.from(body);
  }

  Future<void> _writeConfig(
    String path,
    String tag,
    Map<String, Object?> config,
    ApiAuthSnapshot authSnapshot,
  ) => _adminChange(
    tag,
    () => _dio.post(
      path,
      data: config,
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );
}
