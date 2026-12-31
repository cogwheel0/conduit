import 'dart:convert';

import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show redirectsToHttps;
import 'package:conduit_core/network/unanswered.dart' show UnansweredRequest;
import 'package:dio/dio.dart';

/// A LibreChat request the server refused or could not serve.
class LibreChatApiException implements Exception, KeepsCause {
  const LibreChatApiException({
    required this.message,
    this.statusCode,
    this.code,
    this.cause,
    this.said = false,
    this.inItsJson = false,
    this.inOtherWords = false,
    this.reason,
    this.sent = const [],
    this.needsHttps = false,
    this.unanswered,
  });

  /// Whether the server, saved with http, sent the request on to https
  /// ([redirectsToHttps]).
  final bool needsHttps;

  /// How the request ended, when it got no answer.
  final UnansweredRequest? unanswered;

  /// What the request carried that [message] must not be shown or stored
  /// with. Another session, or none, can be in charge once it is read.
  final List<String> sent;

  /// Why, where Conduit knows it without the server's words: there was no
  /// answer, or none it could use.
  final AnswerErrorCode? reason;

  /// Whether [message] is the server's own, rather than Conduit's.
  final bool said;

  /// Whether [message] came in JSON as LibreChat writes a refusal, and not as
  /// text or a page, which a proxy in front of it may have written.
  final bool inItsJson;

  /// Whether the refusal came with a page, a text or other JSON, which a proxy in
  /// front of LibreChat may have written. Some of LibreChat's own have no body.
  final bool inOtherWords;

  /// What failed before the server answered (a Tailscale refusal, say).
  @override
  final Object? cause;

  /// What the server said, else a short description of what failed.
  final String message;
  final int? statusCode;

  /// The machine-readable code some refusals carry, e.g. `PARENT_NOT_READY`.
  final String? code;

  /// Reads what a failed [response] said: LibreChat answers with
  /// `{message}`, `{error}` or plain text depending on the route.
  static LibreChatApiException fromResponse(
    Response<dynamic>? response, {
    String fallback = 'The LibreChat server refused the request.',
    List<String> sent = const [],
  }) {
    final status = response?.statusCode;
    final body = _decode(response?.data);
    String? message;
    String? code;
    if (body is Map) {
      final rawMessage = body['message'] ?? body['error'];
      if (rawMessage is String && rawMessage.trim().isNotEmpty) {
        message = rawMessage.trim();
      } else if (rawMessage is Map && rawMessage['message'] is String) {
        message = rawMessage['message'] as String;
      }
      final rawCode = body['code'] ?? body['type'];
      if (rawCode is String && rawCode.isNotEmpty) code = rawCode;
    } else if (body is String && body.trim().isNotEmpty && body.length < 300) {
      message = body.trim();
    }
    final said = message != null;
    final inItsJson = said && body is Map;
    message ??= fallback;
    if (status == 403 && message == bannedMessage) {
      return LibreChatBannedException(message: message);
    }
    return LibreChatApiException(
      message: message,
      statusCode: status,
      code: code,
      said: said,
      inItsJson: inItsJson,
      inOtherWords:
          !inItsJson &&
          body != null &&
          !(body is String && body.trim().isEmpty),
      sent: sent,
      needsHttps: redirectsToHttps(response),
    );
  }

  /// `checkBan`'s answer to a banned user or address.
  static const String bannedMessage =
      'Your account has been temporarily banned due to violations of our '
      'service.';

  static Object? _decode(Object? data) {
    if (data is String) {
      final trimmed = data.trim();
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try {
          return jsonDecode(trimmed);
        } on FormatException {
          return data;
        }
      }
    }
    return data;
  }

  @override
  String toString() {
    final codeText = code == null ? '' : ' $code';
    return 'LibreChatApiException(${statusCode ?? '-'}$codeText): $message';
  }
}

/// The session ended: its refresh cookie is missing, expired or revoked, so
/// only signing in again helps.
final class LibreChatSessionExpiredException extends LibreChatApiException {
  const LibreChatSessionExpiredException({
    super.message = 'The LibreChat session has ended. Sign in again.',
    super.statusCode,
  });
}

/// What signs in was not sent: the server's http address leads to [address],
/// its https one (`passwordNeedsHttps`).
final class LibreChatSignInNeedsHttps extends LibreChatApiException {
  LibreChatSignInNeedsHttps(this.address)
    : super(
        message: CoreStrings.of('en').signInHttpsNeeded(address),
        needsHttps: true,
      );

  final String address;
}

/// The server banned this user or address for repeated violations.
final class LibreChatBannedException extends LibreChatApiException {
  const LibreChatBannedException({
    super.message = LibreChatApiException.bannedMessage,
  }) : super(statusCode: 403);
}

/// The server took the request's User-Agent for a non-browser client and
/// refused it, scoring a violation towards a ban. It means a request left
/// without [LibreChatUserAgent]'s header, which is a bug in Conduit.
final class LibreChatIllegalRequestException extends LibreChatApiException {
  const LibreChatIllegalRequestException()
    : super(
        message: 'The LibreChat server refused this app as a client.',
        reason: AnswerErrorCode.refused,
      );

  /// Whether [data], a 200 body, is `uaParser`'s refusal: an SSE error frame
  /// saying "Illegal request".
  ///
  /// The refusal is one short frame, so a longer body, or one that does not
  /// start with that frame, is a real response and is never scanned whole.
  static bool matches(Object? data) {
    const maxLength = 256;
    final String text;
    if (data is String) {
      if (data.length > maxLength) return false;
      text = data;
    } else if (data is List<int>) {
      if (data.length > maxLength) return false;
      text = utf8.decode(data, allowMalformed: true);
    } else {
      return false;
    }
    final trimmed = text.trimLeft();
    return trimmed.startsWith('event: error') &&
        trimmed.contains('Illegal request');
  }
}
