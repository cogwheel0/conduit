import 'dart:async' show TimeoutException;
import 'dart:io'
    show HandshakeException, HttpException, IOException, SocketException;

import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderException;

import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/auth/openwebui_account_security.dart'
    show OpenWebUiChangeOutcome, openWebUiChangeOutcome;
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';

/// What a request that ended without an answer leaves open.
enum UnansweredRequest {
  /// Nothing of it reached the server.
  neverSent,

  /// The connection ended before all of it was handed over: no server can do
  /// what it asks.
  cutOff,

  /// The server may have all of it.
  mayHaveArrived,
}

const _handedOverExtraKey = 'conduit.handedOver';

/// Whether all of a request's body went to the connection. What is still on its
/// way there counts as gone, so false is certain.
final class _HandedOver {
  bool all = false;
}

/// Has [request] note how much of its body goes out, for
/// [unansweredRequestOf]. For each try anew: a repeated one starts over.
void noteHandedOver(RequestOptions request) {
  final handedOver = _HandedOver();
  final onSendProgress = request.onSendProgress;
  request
    ..extra = {...request.extra, _handedOverExtraKey: handedOver}
    ..onSendProgress = (sent, total) {
      handedOver.all = sent >= total;
      onSendProgress?.call(sent, total);
    };
}

const _askedAheadExtraKey = 'conduit.askedAhead';

/// [request], for an error of a question asked ahead of it: the request itself
/// was not sent.
RequestOptions askedAheadOf(RequestOptions request) => request.copyWith(
  extra: {...request.extra, _askedAheadExtraKey: true},
);

/// How [error]'s request ended without an answer; null for one that was
/// answered, or that failed here. No type of [DioException] says it: a server
/// that hangs up after the whole request is a `connectionError`, too, as is one
/// that can't be reached.
UnansweredRequest? unansweredRequestOf(DioException error) {
  // The app's own client puts its reading of the error in its place.
  final cause = switch (error.error) {
    ApiError(:final DioException originalError) => originalError.error,
    final cause => cause,
  };
  final handedOver = error.requestOptions.extra[_handedOverExtraKey];
  // Not known, all of it.
  final under = handedOver is _HandedOver && !handedOver.all
      ? UnansweredRequest.cutOff
      : UnansweredRequest.mayHaveArrived;
  return switch (error.type) {
    DioExceptionType.connectionTimeout => UnansweredRequest.neverSent,
    DioExceptionType.connectionError =>
      cause is HttpException &&
              error.requestOptions.extra[_askedAheadExtraKey] != true
          ? under
          : UnansweredRequest.neverSent,
    // One met while connecting is a `connectionError`; TLS comes before the
    // request.
    DioExceptionType.unknown => switch (cause) {
      HandshakeException() => UnansweredRequest.neverSent,
      SocketException() || HttpException() || TimeoutException() => under,
      _ => null,
    },
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout ||
    DioExceptionType.transformTimeout => under,
    DioExceptionType.badCertificate ||
    DioExceptionType.badResponse ||
    DioExceptionType.cancel => null,
  };
}

/// Whether the change Open WebUI was asked for in the request that ended with
/// [error] may have been made all the same: by core's one rule for changes
/// ([openWebUiChangeOutcome]), but for a request that never got there.
bool openWebUiChangeMayBeMade(DioException error) =>
    error.type != DioExceptionType.cancel &&
    (error.response == null
        ? unansweredRequestOf(error) == UnansweredRequest.mayHaveArrived
        : openWebUiChangeOutcome(error.response!.statusCode) ==
              OpenWebUiChangeOutcome.unknown);

/// Whether [error]'s request got no answer from its server ([unansweredBy]):
/// it did not refuse, and may have taken the request all the same.
bool gotNoAnswer(Object error) => unansweredBy(error) != null;

/// The address that gave [error]'s request no answer, null inside where it
/// isn't known; null for any other error. A proxy that says it can't reach
/// the server behind it answers for itself alone.
({Uri? asked})? unansweredBy(Object error) {
  if (error is ProviderException) return unansweredBy(error.exception);
  if (error is RightsUnread) {
    final cause = error.cause;
    return cause == null ? (asked: null) : unansweredBy(cause);
  }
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
