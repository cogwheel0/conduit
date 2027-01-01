import 'dart:convert';

import 'package:conduit_core/error/error_parser.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show
        answerErrorCodeOf,
        answerServerWords,
        invisibleCharacters,
        kMaxAnswerServerWords,
        withoutKeys;
import 'package:conduit_core/features/chat/services/chat_branch_service.dart'
    show ChatBranchException;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatFailureCode;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show dataBeforeRedirect, sameOriginRedirectStart;
import 'package:conduit_core/services/api_service.dart'
    show KnowledgeUploadRefused;
import 'package:conduit_core/utils/sensitive_value_utils.dart'
    show kLeastSecretCharacters;
import 'package:dio/dio.dart';

/// What a server said as it refused a request, and what the person calls that
/// server: plain text for a line of its own under the app's sentence, never
/// alone.
typedef ServerSaid = ({String name, String words});

/// [raw] as [ServerSaid] by the server called [name], filtered as the words
/// under an answer's error are ([answerServerWords]). Null when nothing is
/// left. [raw] keeps its lines, which can each be about a file of their own; all
/// of them together are as long as one may be, and end with a whole line.
ServerSaid? serverSaidIn(
  String? raw, {
  required String name,
  Iterable<String> secrets = const <String>[],
}) {
  if (answerServerWords(raw, sensitiveValues: secrets) == null) return null;
  // As a whole first: a secret can stand on the line after its label.
  final safe = withoutKeys(
    raw!.replaceAll(invisibleCharacters, ''),
    sensitiveValues: secrets,
  );
  if (safe == null) return null;
  final lines = <String>[];
  var length = 0;
  for (final part in safe.split('\n')) {
    final line = answerServerWords(part, sensitiveValues: secrets);
    if (line == null) continue;
    length += line.runes.length + (lines.isEmpty ? 0 : 1);
    if (length > kMaxAnswerServerWords) break;
    lines.add(line);
  }
  return lines.isEmpty ? null : (name: name, words: lines.join('\n'));
}

/// What somebody typed into [request] that can hold a secret, which a server
/// may quote as it refuses it: an address, also by its parts, a value named as a
/// key or a password, and all of a tool's own settings.
Set<String> typedSecrets(RequestOptions request) {
  // A redirect can have taken what was typed out of it.
  final start = sameOriginRedirectStart(request);
  final settings = start.path.contains('/valves/');
  final found = <String>{};
  void add(String text) {
    if (text.length >= kLeastSecretCharacters) found.add(text);
  }

  void look(Object? value, {bool secret = false}) {
    switch (value) {
      case Map():
        for (final MapEntry(:key, :value) in value.entries) {
          look(value, secret: secret || _secretName.hasMatch('$key'));
        }
      case Iterable():
        for (final part in value) {
          look(part, secret: secret);
        }
      case String():
        final text = value.trim();
        if (secret) add(text);
        final address = _address.hasMatch(text) ? Uri.tryParse(text) : null;
        if (address == null) return;
        add(text);
        add('$address');
        add(address.path);
        if (address.hasQuery) add('${address.path}?${address.query}');
        for (final part
            in '${address.userInfo}/${address.path}/${address.query}'.split(
              RegExp('[/&=]'),
            )) {
          if (_plainWords.contains(part.toLowerCase())) continue;
          add(part);
          try {
            add(Uri.decodeQueryComponent(part));
          } catch (_) {
            // As it was typed, then.
          }
        }
    }
  }

  look(request.data, secret: settings);
  look(dataBeforeRedirect(request), secret: settings);
  return found;
}

/// What stands in many a webhook's address, and in a server's sentence about
/// it.
const _plainWords = {
  'webhook', 'webhooks', 'service', 'services', 'incoming', 'channel', //
  'channels', 'message', 'messages', 'integration', 'integrations',
  'notification', 'notifications', 'notify', 'events', 'workflow', 'workflows',
  'automation', 'automations', 'trigger', 'triggers', 'public',
};

final RegExp _address = RegExp(
  r'^[a-z][a-z0-9+.-]*://\S+$',
  caseSensitive: false,
);
final RegExp _secretName = RegExp(
  r'(^|_|api)key$|token$|secret$|password$',
  caseSensitive: false,
);

/// Where [keepServerSaid] keeps it.
const String _kept = 'serverSaid';

/// Keeps with [error]'s response what it says, read with [said] while the
/// account that asked is at hand.
void keepServerSaid(DioException error, ServerSaid? Function(String?) said) {
  final response = error.response;
  if (response == null) return;
  response.extra[_kept] = said(_reasonIn(response, error));
}

/// What the server said in [error], or null when it said nothing fit to show.
/// A refusal without [keepServerSaid] is the app's own: nothing was asked.
ServerSaid? serverSaid(Object error) => switch (error) {
  DioException(:final response?) => response.extra[_kept] as ServerSaid?,
  KnowledgeUploadRefused(:final said) => said,
  ChatBranchException(:final said) => said,
  LibreChatApiException(said: true, :final message, :final sent) =>
    serverSaidIn(message, name: 'LibreChat', secrets: sent),
  _ => null,
};

/// Why LibreChat did not do what was asked, where the app has a sentence for it:
/// it takes the place of the general one. Null for a refusal that LibreChat gave
/// its own reason for ([serverSaid]), and for any other error. Some sentences
/// are about a message to be answered ("pick another model"): they are only for
/// [aMessage], not for a changed memory, say.
AnswerErrorCode? refusalCode(Object error, {required bool aMessage}) {
  if (error is! LibreChatApiException) return null;
  final code =
      libreChatFailureCode(error) ??
      switch (error.statusCode) {
        final _ when serverSaid(error) != null => null,
        null => null,
        401 => AnswerErrorCode.signedOut,
        final status => answerErrorCodeOf(status: status),
      };
  return aMessage || _trueOfAnyRequest.contains(code) ? code : null;
}

const _trueOfAnyRequest = {
  AnswerErrorCode.unreachable,
  AnswerErrorCode.timedOut,
  AnswerErrorCode.signedOut,
  AnswerErrorCode.tooManyRequests,
  AnswerErrorCode.serverProblem,
  AnswerErrorCode.accountBlocked,
  AnswerErrorCode.libreChatHttpsOnly,
};

String? _reasonIn(Response<dynamic> response, DioException error) =>
    switch (_decoded(response.data)) {
      {'detail': final String detail} => detail,
      final Object data when data is Map || data is String =>
        ErrorParser().parseErrorResponse(data).message,
      _ => null,
    };

/// [data], read where the request asked for its bytes: as JSON, or not at all.
Object? _decoded(Object? data) {
  if (data is! List<int>) return data;
  try {
    return jsonDecode(utf8.decode(data, allowMalformed: true));
  } on FormatException {
    return null;
  }
}
