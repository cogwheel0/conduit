part of 'api_service.dart';

/// Open WebUI's admin config (`/api/v1/auths/admin/config`), for the admin
/// panel's settings.
///
/// The server keeps no version of it and replaces every field of its form
/// on a save, so a caller builds each save from a read made just before it
/// (`openWebUiAdminConfigBody`). Writes go through the user calls' change
/// path: bound to the asking account's credentials, their outcome by
/// `openWebUiChangeOutcome`, never retried, no value logged.
mixin _AdminSettingsApi on _ApiServiceBase, _AdminUsersApi {
  static const String _path = '/api/v1/auths/admin/config';

  /// The admin config as stored, every field of the server's form.
  Future<Map<String, Object?>> getAdminConfig({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        _path,
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError('admin-config', e, authSnapshot, changes: false);
    }
    final body = response.data;
    if (body is! Map) {
      throw _adminFailure(
        'admin-config',
        OpenWebUiAdminFailure.unreachable,
        200,
      );
    }
    return Map<String, Object?>.from(body);
  }

  /// Saves [config], a whole admin config. Its answer is not read: the
  /// caller reads the config again to tell what was stored.
  Future<void> saveAdminConfig(
    Map<String, Object?> config, {
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'admin-config',
    () => _dio.post(
      _path,
      data: config,
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );
}
