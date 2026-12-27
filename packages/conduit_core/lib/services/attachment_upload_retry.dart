/// When an attachment upload that failed may be tried again, and how soon:
/// the rules [AttachmentUploadQueue] follows, shared with the desktop
/// daemon's `/upload`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:dio/dio.dart';

/// What an upload failure says about trying again.
enum UploadFailureKind {
  /// No connection was made, so no byte reached the server: wait for the
  /// network and try again, without spending the retry budget.
  offline,

  /// The request may have reached the server before it failed. Open WebUI and
  /// LibreChat give every upload a new id, so another try could store the file
  /// twice: only the user may ask for it.
  indeterminate,

  /// The server takes files at its https address only, and this one is http:
  /// not tried again, as the file goes out unencrypted each time.
  needsHttps,

  /// The server answered and refused, or got only a part of the file, which it
  /// can't store, or something else failed: tried again a few times
  /// ([kUploadMaxRetries]), with growing delays.
  retryable,
}

/// How many attempts a retryable failure gets in all.
const int kUploadMaxRetries = 4;

const Duration _baseRetryDelay = Duration(seconds: 5);
const Duration _maxRetryDelay = Duration(minutes: 5);

/// What [error] says about trying the upload again.
UploadFailureKind classifyUploadFailure(Object error) {
  if (failedForHttps(error) ||
      error is LibreChatApiException && error.needsHttps) {
    return UploadFailureKind.needsHttps;
  }
  final unanswered = switch (error) {
    DioException() => unansweredRequestOf(error),
    LibreChatApiException(:final unanswered) => unanswered,
    SocketException() ||
    TimeoutException() ||
    HandshakeException() ||
    HttpException() => UnansweredRequest.mayHaveArrived,
    _ => null,
  };
  return switch (unanswered) {
    UnansweredRequest.neverSent => UploadFailureKind.offline,
    UnansweredRequest.mayHaveArrived => UploadFailureKind.indeterminate,
    UnansweredRequest.cutOff || null => UploadFailureKind.retryable,
  };
}

/// How long to wait before attempt [retryCount] + 1: 5 s doubling to at most
/// 5 min, plus up to a second of jitter so many waiting uploads do not all
/// go at once.
Duration uploadRetryDelay(int retryCount, {Random? random}) {
  final base = _baseRetryDelay.inMilliseconds;
  final exp = min(
    base * pow(2, retryCount - 1),
    _maxRetryDelay.inMilliseconds.toDouble(),
  ).toInt();
  final jitter = (random ?? Random()).nextInt(1000);
  return Duration(milliseconds: exp + jitter);
}
