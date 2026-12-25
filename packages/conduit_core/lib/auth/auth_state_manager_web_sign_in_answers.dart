part of 'auth_state_manager.dart';

// What a refused web sign-in request or exchange means.

/// [error], a refused web sign-in request or exchange, as its failure, or
/// null for one a later try may answer (no answer, 5xx, 429).
OpenWebUiWebSignInFailure? _webSignInFailureFrom(Object error) {
  if (error is! DioException) return null;
  final response = error.response;
  if (response == null) return null;
  final data = response.data;
  final detail = data is Map ? data['detail'] : null;
  return switch (response.statusCode) {
    403 when detail == 'Bearer sessions are disabled.' =>
      OpenWebUiWebSignInFailure.disabled,
    404 || 405 => OpenWebUiWebSignInFailure.unsupported,
    400 || 401 || 403 || 422 => OpenWebUiWebSignInFailure.refused,
    _ => null,
  };
}
