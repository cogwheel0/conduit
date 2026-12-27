part of 'api_service.dart';

/// Open WebUI's `/api/v1/evaluations` family: feedback on answers.
///
/// Only the two calls a rating needs. The leaderboard and the admin exports
/// live in the same router and belong to the workspace, not the chat.
mixin _EvaluationsApi on _ApiServiceBase {
  /// POST `/api/v1/evaluations/feedback`: files a new feedback record.
  Future<Map<String, dynamic>> createFeedback(
    Map<String, dynamic> feedback,
  ) async {
    final response = await _dio.post(
      '/api/v1/evaluations/feedback',
      data: feedback,
    );
    return _requireResponseMap(response.data, 'createFeedback');
  }

  /// POST `/api/v1/evaluations/feedback/{id}`: replaces a record. Null when
  /// it no longer exists, which is the caller's cue to file a new one.
  Future<Map<String, dynamic>?> updateFeedback(
    String id,
    Map<String, dynamic> feedback,
  ) async {
    try {
      final response = await writeOnce(
        () => _dio.post(_feedbackPath(id), data: feedback),
        isGone: () async => !await feedbackExists(id),
      );
      return _coerceResponseMap(response.data);
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404 && isOpenWebUiError(e.response)) return null;
      rethrow;
    }
  }

  /// GET `/api/v1/evaluations/feedback/{id}`: whether the record is still
  /// there (the account's own).
  Future<bool> feedbackExists(String id) async {
    try {
      await sureOf404(() => _dio.get(_feedbackPath(id)));
      return true;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404 && isOpenWebUiError(e.response)) {
        return false;
      }
      rethrow;
    }
  }

  /// DELETE `/api/v1/evaluations/feedback/{id}`. False when already gone.
  Future<bool> deleteFeedback(String id) async {
    try {
      await writeOnce(
        () => _dio.delete(_feedbackPath(id)),
        isGone: () async => !await feedbackExists(id),
      );
      return true;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404 && isOpenWebUiError(e.response)) {
        return false;
      }
      rethrow;
    }
  }

  /// One record's path. The id comes from the server's chat, so it stays
  /// one path segment: its slashes are encoded, and an id a URL would read
  /// as a step up or no step (`..`, `.`, nothing) is refused.
  String _feedbackPath(String id) {
    final trimmed = id.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') {
      throw ArgumentError.value(id, 'id', 'not an evaluation id');
    }
    return '/api/v1/evaluations/feedback/${Uri.encodeComponent(id)}';
  }
}
