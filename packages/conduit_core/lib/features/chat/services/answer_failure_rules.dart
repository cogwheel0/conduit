/// The one place a failure becomes what an answer stores for it: a code, the
/// connection's name and the server's words ([AnswerFailure]), beside the
/// same said in English (`ChatMessageError.content`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show TlsException;

import 'package:dio/dio.dart';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/direct_refusal_words.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

export 'package:conduit_core/models/answer_failure.dart';

/// The longest text of a server's that is shown, in Unicode scalars.
const int kMaxAnswerServerWords = 512;

/// Who an answer was asked of, as its error names it.
final class AnswerSource {
  const AnswerSource(this.kind, {this.name, this.secrets = const []});

  AnswerSource.direct(DirectConnectionProfile profile)
    : kind = profile.isAppleOnDevice || profile.isApplePrivateCloudCompute
          ? profile.name
          : profile.isOpenRouter
          ? 'OpenRouter'
          : profile.isOllamaCloud
          ? 'Ollama Cloud'
          : profile.adapterKey == kOllamaAdapterKey
          ? 'Ollama'
          : profile.isOpenAiPlatform
          ? 'OpenAI'
          : genericKind,
      name = profile.name,
      // A Direct run takes its own out before its words leave it.
      secrets = const [];

  static const String genericKind = 'the provider';

  /// The product or, for a server of no known kind, [genericKind]. In the
  /// English text a synced chat takes to its server, where [name], which a
  /// person chose, must not go.
  final String kind;

  /// What the person calls it.
  final String? name;

  /// What this app sent it, taken out of what it said.
  final Iterable<String> secrets;

  String get shownName {
    final own = name?.trim() ?? '';
    return own.isEmpty ? kind : own;
  }
}

/// The error an answer of [source] stores for [code]. [words] is what the
/// server said, as it came or filtered already.
ChatMessageError answerErrorFor(
  AnswerErrorCode code,
  AnswerSource source, {
  String? words,
}) {
  final failure = AnswerFailure(
    code,
    name: source.shownName,
    words: answerServerWords(words, sensitiveValues: source.secrets),
  );
  return ChatMessageError(
    content: answerErrorEnglish(code, kind: source.kind, words: failure.words),
    failure: failure,
  );
}

/// [code]'s sentence in English, about a server of [kind], with [words] after
/// it when there are any.
String answerErrorEnglish(
  AnswerErrorCode code, {
  required String kind,
  String? words,
}) => _answerErrorSentence(
  code,
  strings: CoreStrings.of('en'),
  kind: kind,
  words: words,
);

String _answerErrorSentence(
  AnswerErrorCode code, {
  required CoreStrings strings,
  required String kind,
  String? words,
}) {
  String capitalized(String text) =>
      text.isEmpty ? text : text[0].toUpperCase() + text.substring(1);
  final sentence = capitalized(switch (code) {
    AnswerErrorCode.unreachable => strings.answerErrorUnreachable(kind),
    AnswerErrorCode.timedOut => strings.answerErrorTimedOut(kind),
    AnswerErrorCode.cutOff => strings.answerErrorCutOff,
    AnswerErrorCode.keyRejected => strings.answerErrorKeyRejected(kind),
    AnswerErrorCode.signedOut => strings.answerErrorSignedOut(kind),
    AnswerErrorCode.noCredit => strings.answerErrorNoCredit,
    AnswerErrorCode.tooManyRequests => strings.answerErrorTooManyRequests(kind),
    AnswerErrorCode.dailyLimit => strings.answerErrorDailyLimit(kind),
    AnswerErrorCode.serverProblem => strings.answerErrorServerProblem(kind),
    AnswerErrorCode.refused => strings.answerErrorRefused(kind),
    AnswerErrorCode.modelUnavailable => strings.answerErrorModelUnavailable(kind),
    AnswerErrorCode.imageModelUnavailable =>
      strings.answerErrorImageModelUnavailable(kind),
    AnswerErrorCode.chatTooLong => strings.answerErrorChatTooLong,
    AnswerErrorCode.declined => strings.answerErrorDeclined(kind),
    AnswerErrorCode.unreadable => strings.answerErrorUnreadable(kind),
    AnswerErrorCode.toolServer => strings.answerErrorToolServer(kind),
    AnswerErrorCode.tooManyTools => strings.answerErrorTooManyTools,
    AnswerErrorCode.optionsConflict => strings.answerErrorOptionsConflict,
    AnswerErrorCode.accountBlocked => strings.answerErrorAccountBlocked(kind),
    AnswerErrorCode.httpsOnly => strings.serverTakesHttpsOnly,
    AnswerErrorCode.hermesReadOnly => strings.answerErrorHermesReadOnly,
    AnswerErrorCode.hermesChatGone => strings.answerErrorHermesChatGone,
    AnswerErrorCode.hermesUnsure => strings.answerErrorHermesUnsure,
    AnswerErrorCode.hermesTooOld => strings.answerErrorHermesTooOld,
    AnswerErrorCode.hermesSavedMessage => strings.answerErrorHermesSavedMessage,
    AnswerErrorCode.unknown => strings.answerErrorUnknown,
    AnswerErrorCode.toolsUnsupported => strings.directModelToolsUnsupported,
    AnswerErrorCode.tooManyImages => strings.directModelTooManyImages,
  });
  return words == null
      ? sentence
      : '$sentence ${capitalized(strings.answerErrorServerSays(kind, words))}';
}

/// What [error]'s banner says in English, on every platform. Never its raw
/// text where that can be a server's: a known reason is said with the words
/// that were filtered when it was read, any other text without keys.
String answerErrorText(ChatMessageError error) {
  final content = error.content ?? '';
  final failure = error.failure;
  final code = failure?.known;
  if (failure == null || code == null) return withoutKeys(content) ?? '';
  // Read from a server's copy, its account not at hand: nothing is filtered
  // yet, and the text says more than the sentence.
  final said = failure.name == null ? answerServerWords(content) : null;
  return said ??
      answerErrorEnglish(
        code,
        kind: failure.name ?? AnswerSource.genericKind,
        words: answerServerWords(failure.words),
      );
}

/// What [error] says in [strings]' language without the server's words, for a
/// voice call: they can hold prompts or keys, and are never said there.
String? answerErrorWithoutWords(ChatMessageError error, CoreStrings strings) {
  final failure = error.failure;
  final code = failure?.known;
  return failure == null || code == null
      ? error.content
      : _answerErrorSentence(
          code,
          strings: strings,
          kind: switch (failure.name) {
            null || AnswerSource.genericKind => strings.answerErrorProvider,
            final name => name,
          },
        );
}

/// What a provider's failure means, from its HTTP [status], the `code` or
/// `type` it gave ([providerCode]) and, for the two refusals no provider has
/// a code for, its [words]. A code outranks the rest: the status can stand for
/// several things, and the words can mention anything. Nothing is read from
/// numbers in the words.
///
/// [ownKey] says the refused key is the person's own, saved in the app, and
/// [limitsImages] that Images per Request in the app's settings has a say in
/// what was sent.
AnswerErrorCode answerErrorCodeOf({
  int? status,
  String? providerCode,
  String? words,
  bool ownKey = false,
  bool limitsImages = false,
}) {
  if (_codeMeaning(providerCode, ownKey: ownKey) case final meaning?) {
    return meaning;
  }
  final refusal = status == null || (status >= 400 && status < 500);
  if (words != null && refusal) {
    if (refusesToolDefinitions(words)) return AnswerErrorCode.toolsUnsupported;
    if (limitsImages && refusesImageCount(words)) {
      return AnswerErrorCode.tooManyImages;
    }
  }
  return switch (status) {
    401 when ownKey => AnswerErrorCode.keyRejected,
    402 => AnswerErrorCode.noCredit,
    408 || 504 => AnswerErrorCode.timedOut,
    429 => AnswerErrorCode.tooManyRequests,
    final status? when status >= 500 => AnswerErrorCode.serverProblem,
    _? => AnswerErrorCode.refused,
    // It said it failed: with a reason, what it said is worth showing.
    null when words != null => AnswerErrorCode.refused,
    null => AnswerErrorCode.serverProblem,
  };
}

/// Whether a provider's machine [code] names a reason Conduit knows.
bool providerCodeSaysWhy(String code) =>
    _codeMeaning(code, ownKey: true) != null;

/// What a provider's machine [code] says by itself; null for one that names no
/// reason, such as `invalid_request_error`, or that Conduit doesn't know.
AnswerErrorCode? _codeMeaning(String? code, {required bool ownKey}) =>
    switch (code?.trim().toLowerCase()) {
      'insufficient_quota' || 'token_balance' => AnswerErrorCode.noCredit,
      'rate_limit_exceeded' ||
      'rate_limit_error' ||
      'overloaded_error' ||
      'concurrent' ||
      'message_limit' ||
      // LibreChat's for its provider's rate limit and for no credit left.
      'model_rate_limit' => AnswerErrorCode.tooManyRequests,
      'model_not_found' ||
      'illegal_model_request' => AnswerErrorCode.modelUnavailable,
      'context_length_exceeded' ||
      'input_length' ||
      'final_context_overflow' ||
      'empty_messages' => AnswerErrorCode.chatTooLong,
      'content_filter' ||
      'content_policy_violation' ||
      'moderation' ||
      'refusal' => AnswerErrorCode.declined,
      'invalid_api_key' ||
      'authentication_error' when ownKey => AnswerErrorCode.keyRejected,
      'model_stream_closed' => AnswerErrorCode.cutOff,
      'model_stream_stalled' => AnswerErrorCode.timedOut,
      'ban' => AnswerErrorCode.accountBlocked,
      'server_error' ||
      'internal_server_error' ||
      'api_error' => AnswerErrorCode.serverProblem,
      _ => null,
    };

/// The status and machine code in an error [body] of any shape a provider
/// uses: `{"error": {"code": ...}}`, a bare error, one inside `detail`,
/// `content` or `message`, or JSON text of one. OpenRouter's `code` is the
/// HTTP status. A code that says why stands before one that doesn't
/// ("invalid_request_error"), wherever they are.
({int? status, String? code}) providerErrorCodeIn(Object? body) {
  int? status;
  String? code;
  String? vagueCode;
  void read(Object? value, int depth) {
    if (depth > 5) return;
    if (value is String) {
      final trimmed = value.trim();
      if (!trimmed.startsWith('{') || trimmed.length > 64 * 1024) return;
      try {
        read(jsonDecode(trimmed), depth + 1);
      } on FormatException {
        // Words that start with a brace.
      }
      return;
    }
    if (value is! Map) return;
    for (final key in const ['error', 'detail']) {
      read(value[key], depth + 1);
    }
    for (final key in const ['code', 'type']) {
      final found = value[key];
      if (found is int && found >= 400 && found < 600) {
        status ??= found;
      } else if (found is String && _machineCode.hasMatch(found)) {
        if (_codeMeaning(found, ownKey: true) == null) {
          vagueCode ??= found;
        } else {
          code ??= found;
        }
      }
    }
    final given = value['status'] ?? value['status_code'];
    if (given is int && given >= 400 && given < 600) status ??= given;
    if (code != null) return;
    // None of its own that says why: a gateway can pass one on in the text.
    for (final key in const ['content', 'message']) {
      read(value[key], depth + 1);
    }
  }

  read(body, 0);
  return (status: status, code: code ?? vagueCode);
}

final RegExp _machineCode = RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{1,63}$');

/// [read], just read from a server's copy of an answer, or [known], the error
/// this device has for it, when both say the same: the copy often lacks what
/// [known] was read with. A reason never gives way to a vaguer one, a more
/// exact one keeps the name and words this device has for the error, and an
/// error with another text is another error.
ChatMessageError keptAnswerError(
  ChatMessageError read,
  ChatMessageError? known,
) {
  int exactness(AnswerFailure? failure) => switch (failure?.known) {
    null || AnswerErrorCode.unknown => 0,
    AnswerErrorCode.refused || AnswerErrorCode.serverProblem => 1,
    // A status alone says these, also of a model without credit (429).
    AnswerErrorCode.tooManyRequests || AnswerErrorCode.timedOut => 2,
    _ => 3,
  };
  if (known == null ||
      known == read ||
      (known.content ?? '') != (read.content ?? '') ||
      read.relay != null) {
    return read;
  }
  final here = exactness(known.failure), there = exactness(read.failure);
  if (known.relay != null ||
      here > there ||
      // Of two alike, the one read with its account at hand.
      here == there &&
          (known.failure?.name != null || read.failure?.name == null)) {
    return known;
  }
  final code = read.failure?.known;
  // Neither can be read by this version: the copy's is as good.
  if (code == null) return read;
  return read.copyWith(
    failure: AnswerFailure(
      code,
      name: known.failure?.name ?? read.failure!.name,
      words: read.failure!.words ?? known.failure?.words,
    ),
  );
}

/// What an exception no backend gave a reason for means: a request that got
/// no answer, ran out of time, or was refused with a status.
AnswerErrorCode answerErrorCodeOfException(Object error) {
  if (error is TimeoutException) return AnswerErrorCode.timedOut;
  if (error is FormatException) return AnswerErrorCode.unreadable;
  if (error is! DioException) return AnswerErrorCode.unknown;
  if (error.response?.statusCode case final status?) {
    return answerErrorCodeOf(status: status);
  }
  return switch (error.type) {
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout => AnswerErrorCode.timedOut,
    DioExceptionType.connectionError ||
    DioExceptionType.badCertificate => AnswerErrorCode.unreachable,
    _ when error.error is TlsException => AnswerErrorCode.unreachable,
    _ => AnswerErrorCode.unknown,
  };
}

/// What a server said, safe to store and to show as plain text; null when
/// there is nothing fit to show.
///
/// Secrets go first, on the whole text, so none survives as a fragment. A
/// page of HTML or a JSON body is not words. What is left keeps neither
/// control characters nor the invisible ones that reorder or hide text, so
/// it cannot make its line, or the app's own sentence, read as another.
String? answerServerWords(
  String? raw, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  if (raw == null) return null;
  // Before anything is cut: a cut can end inside a secret.
  if (raw.length > 64 * 1024) return null;
  final safe = withoutKeys(
    raw.replaceAll(_invisible, ''),
    sensitiveValues: sensitiveValues,
  );
  if (safe == null) return null;
  var words = '';
  for (final part in safe.split(_lineBreak)) {
    final line = part.replaceAll(_blank, ' ').trim();
    if (line.isEmpty) continue;
    // A header's value is masked to the end of its line, so its line stays
    // one: filtered again, the words after it would go with it.
    words = words.isEmpty
        ? line
        : '$words${_maskedHeader.hasMatch(words) ? '\n' : ' '}$line';
    // More than is shown: a scalar takes two of these at most.
    if (words.length > 2 * kMaxAnswerServerWords) break;
  }
  if (words.isEmpty || _html.hasMatch(words) || _holdsJson(words)) return null;
  final scalars = words.runes;
  return scalars.length <= kMaxAnswerServerWords
      ? words
      : '${String.fromCharCodes(scalars.take(kMaxAnswerServerWords - 1))}…';
}

/// [text] without [sensitiveValues] and what reads as a key; null when that
/// can't be told.
String? withoutKeys(
  String text, {
  Iterable<String> sensitiveValues = const <String>[],
}) => redactSecretsAndCredentialLabels(
  text,
  sensitiveValues: sensitiveValues,
)?.replaceAllMapped(
  _urlSecrets,
  (match) => '${match[1]}[REDACTED]',
).replaceAll(_keyShaped, '[REDACTED]');

/// [text] without [secrets], else as it is; null, as for none, when they are
/// too many to look for. In JSON a secret can be spelled with escapes.
String? withoutSecrets(String? text, Iterable<String> secrets) {
  if (text == null) return null;
  final spelled = secretsAsSpelled(secrets);
  return spelled.any(text.contains)
      ? withoutKeys(text, sensitiveValues: spelled)
      : text;
}

/// Zero-width characters, the marks and overrides that change a text's
/// direction, and the deprecated tag characters.
final RegExp _invisible = RegExp(
  r'[\u00AD\u061C\u180E\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFEFF]'
  r'|[\u{E0000}-\u{E007F}]',
  unicode: true,
);

/// A URL's user info, or a query value whose name says it is a secret.
final RegExp _urlSecrets = RegExp(
  r'(://(?=[^\s/@]+@)|[?&](?:[\w.-]*(?:key|token|secret|signature|password|auth|code|sig))=)'
  r'[^\s&#@"<>]+',
  caseSensitive: false,
);

/// Keys as providers write them (`sk-...`, `gsk_...`, `AIza...`, a JWT),
/// which a refusal may quote.
final RegExp _keyShaped = RegExp(
  r'\b(?:sk|pk|rk|gsk|xai|hf|ghp|gho|key)[-_][A-Za-z0-9_*.-]{6,}'
  r'|\bAIza[A-Za-z0-9_-]{10,}'
  r'|\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_.-]+',
);

final RegExp _lineBreak = RegExp(r'[\r\n]+');

/// A line that ends in a header whose value was taken out.
final RegExp _maskedHeader = RegExp(
  r'\b(?:authorization|cookie)\b\s*:\s*\[REDACTED\]$',
  caseSensitive: false,
);

final RegExp _blank = RegExp(r'[\s\u0000-\u001F\u007F-\u009F\u2028\u2029]+');

final RegExp _html = RegExp(
  r'<!doctype|<!--|</?[a-z][a-z0-9-]*(?:\s[^<>]*)?/?>',
  caseSensitive: false,
);

bool _holdsJson(String words) =>
    words.startsWith('{') ||
    _jsonArray.hasMatch(words) ||
    _jsonField.hasMatch(words);

/// Not a label words can start with: "[429] Slow down", "[Errno 61] ...".
final RegExp _jsonArray = RegExp(
  r'^\[\s*(?:[\[{"]|\]$|(?:-?[\d.]+|null|true|false)\s*(?:,|\]$))',
);

final RegExp _jsonField = RegExp(r'''\{\s*["'][^"']{1,64}["']\s*:''');
