import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';

/// What a log may say of [error]: its kind, and a server's status. Its text can
/// name the user's server or a file.
Map<String, Object?> errorKind(Object error) => {
  'errorType': error.runtimeType.toString(),
  if (error is DioException) ...{
    'kind': error.type.name,
    'status': ?error.response?.statusCode,
  },
};

/// Logs that [event] happened, with [errorKind] of what caused it.
void logErrorKind(
  String event,
  Object error,
  StackTrace? stackTrace, {
  required String scope,
}) => DebugLogger.error(
  event,
  scope: scope,
  data: errorKind(error),
  stackTrace: stackTrace,
);
