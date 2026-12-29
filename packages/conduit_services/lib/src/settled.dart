import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/models/answer_unreadable.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:dio/dio.dart';

export 'package:conduit_core/utils/read_settled.dart';

/// How the daemon's providers retry a failed build.
///
/// Riverpod 3 retries a provider that throws an [Exception] -- ten times,
/// backing off to 6.4 s -- and its `.future` waits for the last attempt.
/// A server's refusal is a `DioException` like any other, so a workspace
/// item that had been deleted took 42 s to come back as not found, and
/// the window sat on a spinner meanwhile. An answer from the server is an
/// answer: a 4xx is not retried. A dropped connection or a 5xx still is,
/// as before.
Duration? daemonProviderRetry(int retryCount, Object error) {
  if (error is Error) return null;
  // Read again when Tailscale lets it go (`TailscaleRefusedReads`).
  if (tailscaleRefusalIn(error) != null) return null;
  final status = switch (error) {
    DioException(:final response) => response?.statusCode,
    ApiError(:final statusCode) => statusCode,
    _ => null,
  };
  if (status != null && status >= 400 && status < 500) return null;
  if (error is AnswerUnreadable) return null;
  if (retryCount >= 10) return null;
  final ms = 200 * (1 << retryCount);
  return Duration(milliseconds: ms > 6400 ? 6400 : ms);
}
