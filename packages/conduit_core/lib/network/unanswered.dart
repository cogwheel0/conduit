import 'dart:io' show HandshakeException, IOException, SocketException;

import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderException;

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';

/// Whether [error] surfaced before a connection to the server was established:
/// no byte of the request can have reached it.
bool neverConnected(DioException error) => switch (error.type) {
  DioExceptionType.connectionTimeout || DioExceptionType.connectionError => true,
  DioExceptionType.unknown =>
    error.error is SocketException || error.error is HandshakeException,
  DioExceptionType.sendTimeout ||
  DioExceptionType.receiveTimeout ||
  DioExceptionType.transformTimeout ||
  DioExceptionType.badCertificate ||
  DioExceptionType.badResponse ||
  DioExceptionType.cancel => false,
};

/// Whether [error]'s request got no answer from its server ([unansweredBy]):
/// it did not refuse, and may have taken the request all the same.
bool gotNoAnswer(Object error) => unansweredBy(error) != null;

/// The address that gave [error]'s request no answer, null inside where it
/// isn't known; null for any other error. A proxy that says it can't reach
/// the server behind it answers for itself alone.
({Uri? asked})? unansweredBy(Object error) {
  if (error is ProviderException) return unansweredBy(error.exception);
  if (tailscaleRefusalIn(error) != null) return null;
  switch (error) {
    case DioException(:final type, :final response, :final requestOptions):
      final cause = error.error;
      final unanswered = switch (type) {
        DioExceptionType.connectionError ||
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => true,
        // A connection cut off half way.
        DioExceptionType.unknown when response == null =>
          cause is IOException ||
              cause is ApiError && unansweredBy(cause) != null,
        _ => const {502, 503, 504}.contains(response?.statusCode),
      };
      // The server's saved address, also where that sends on to HTTPS.
      return unanswered
          ? (asked: sameOriginRedirectStart(requestOptions))
          : null;
    case ApiError(:final DioException originalError):
      return unansweredBy(originalError);
    case ApiError(type: ApiErrorType.network || ApiErrorType.timeout) ||
        ApiError(statusCode: 502 || 503 || 504):
      return (asked: null);
    default:
      return null;
  }
}
