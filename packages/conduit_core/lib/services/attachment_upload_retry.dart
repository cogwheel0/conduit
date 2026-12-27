/// When an attachment upload that failed may be tried again, and how soon:
/// the rules [AttachmentUploadQueue] follows, shared with the desktop
/// daemon's `/upload`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerServerWords;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:dio/dio.dart';

/// The last error of a file whose upload broke off once it may have arrived, or
/// was under way as the app ended.
const String kUploadOutcomeUnknownError = 'UploadOutcomeUnknown';

/// Whether [error] is that. Rows stored by an earlier version say it in words.
bool uploadOutcomeUnknown(String? error) =>
    error != null &&
    (error == kUploadOutcomeUnknownError ||
        error.startsWith('Upload outcome is indeterminate;') ||
        error.startsWith('Upload was interrupted after it started;'));

/// What a file is stored with that the server refused for good
/// ([refusedForGood]), with the [reason] it gave ([uploadServerReason]): its
/// last error, so that both are known after a restart.
String uploadRefusedError(String? reason) =>
    reason == null ? _refused : '$_refused: $reason';

const _refused = 'UploadRefused';

/// The refusal in [error], a file's last one, or null when it is no refusal.
({String? reason})? uploadRefusalIn(String? error) => switch (error) {
  _refused => (reason: null),
  final text? when text.startsWith('$_refused: ') => (
    reason: text.substring(_refused.length + 2),
  ),
  _ => null,
};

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

/// Whether the server knows the file and won't have it: too large, of a kind
/// it doesn't take, or from an account that may not add any. Another try gets
/// the same answer. Too large is so whoever says it. The rest counts in the
/// server's own words only: a sign-in proxy in front of it answers 403 too
/// once its session is over, and the file goes through after the next sign-in.
/// Open WebUI answers 400 for a kind it doesn't take, and for a disk that
/// failed it as well, so its words tell those apart. LibreChat's 403 for an
/// account that may not upload is known by its words too, as a proxy can answer
/// in JSON.
bool refusedForGood(Object error) => switch (error) {
  DioException(:final response?) => switch (response.statusCode) {
    HttpStatus.requestEntityTooLarge => true,
    HttpStatus.forbidden ||
    HttpStatus.unsupportedMediaType => isOpenWebUiError(response),
    HttpStatus.badRequest =>
      _openWebUiReason(response)?.contains('is not allowed') ?? false,
    _ => false,
  },
  LibreChatApiException(:final statusCode, :final inItsJson, :final message) =>
    switch (statusCode) {
      HttpStatus.requestEntityTooLarge => true,
      HttpStatus.unsupportedMediaType => inItsJson,
      HttpStatus.forbidden =>
        inItsJson && message.contains('Insufficient permissions'),
      _ => false,
    },
  _ => false,
};

/// What the server itself gave as the reason in [error], as one short line of
/// plain text to show under the app's own words: null for a page, and for
/// anything a proxy in front of the server may have written.
String? uploadServerReason(Object error) {
  final words = switch (error) {
    DioException(:final response?) => answerServerWords(
      _openWebUiReason(response),
    ),
    LibreChatApiException(:final message, :final sent, inItsJson: true) =>
      answerServerWords(message, sensitiveValues: sent),
    _ => null,
  };
  final line = words?.replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
  if (line.isEmpty) return null;
  final runes = line.runes;
  return runes.length <= _reasonLength
      ? line
      : '${String.fromCharCodes(runes.take(_reasonLength - 1)).trimRight()}…';
}

/// About two lines, where the place that shows it cannot cut it.
const _reasonLength = 90;

String? _openWebUiReason(Response<dynamic> response) => switch (response.data) {
  {'detail': final String detail} when isOpenWebUiError(response) => detail,
  _ => null,
};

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
