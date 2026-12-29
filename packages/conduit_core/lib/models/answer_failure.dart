import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Why an answer (or a call) failed, one value per sentence the app says
/// (`answerError…` in `lib/l10n/app_en.arb`). Stored by its name and sent on
/// the protocol as [wireType], so neither may be renamed.
enum AnswerErrorCode {
  /// No answer from the server at all.
  unreachable,
  timedOut,

  /// The stream ended before the answer did.
  cutOff,
  keyRejected,
  signedOut,
  noCredit(showsWords: true),
  tooManyRequests(showsWords: true),

  /// Private Cloud Compute's own limit.
  dailyLimit,

  /// The server failed, or said "failed" without a reason.
  serverProblem(showsWords: true),

  /// Any refusal nothing more is known about.
  refused(showsWords: true),
  modelUnavailable(showsWords: true),

  /// The model that makes pictures, chosen in Settings, not the chat's.
  imageModelUnavailable(showsWords: true),
  chatTooLong(showsWords: true),
  declined(showsWords: true),

  /// Broken, empty or too large.
  unreadable,

  /// `name` is the tool server's.
  toolServer,
  tooManyTools,
  optionsConflict,
  accountBlocked,

  /// The server sends its http address on to https, and only reads follow.
  httpsOnly,

  /// The same of a LibreChat server, whose address is no setting of its
  /// account: what is left is to sign in at the other one.
  libreChatHttpsOnly,

  /// No answer came to a message, nor to the question whether it arrived: it
  /// must not be sent again blindly.
  maybeSent,
  hermesReadOnly,
  hermesChatGone,

  /// Hermes may have finished the run: it must not be sent again blindly.
  hermesUnsure,
  hermesTooOld,

  /// Hermes saved the message and runs it later.
  hermesSavedMessage,
  unknown,

  /// These two show sentences older answers also get, recognized by their
  /// text there.
  toolsUnsupported,
  tooManyImages;

  const AnswerErrorCode({this.showsWords = false});

  /// Whether the server's own words follow on a second line.
  final bool showsWords;

  static AnswerErrorCode? parse(Object? code) =>
      values.where((value) => value.name == code).firstOrNull;
}

/// The key of [AnswerFailure] in a message's stored `error` map, beside Open
/// WebUI's own `content`. Kept on the device: `ApiService` takes it out of
/// every request and an export out of its file ([withoutAnswerFailures]).
const String kAnswerFailureKey = 'conduitError';

/// Why an answer failed: a code, and what its sentence names.
@immutable
final class AnswerFailure {
  AnswerFailure(AnswerErrorCode code, {this.name, String? words})
    : code = code.name,
      words = code.showsWords ? words : null;

  const AnswerFailure._(this.code, this.name, this.words);

  /// An [AnswerErrorCode]'s name, or one a newer version stored.
  final String code;

  /// The connection or server, as the person named it, else its kind.
  final String? name;

  /// What the server said, filtered (`answerServerWords`). Untrusted: shown
  /// as plain text only.
  final String? words;

  /// [code], or null for one this version does not know: `content` is shown.
  AnswerErrorCode? get known => AnswerErrorCode.parse(code);

  static AnswerFailure? fromJson(Object? json) {
    if (json is! Map) return null;
    final code = json['code'];
    if (code is! String || code.isEmpty) return null;
    String? text(String key) => switch (json[key]) {
      final String value when value.trim().isNotEmpty => value,
      _ => null,
    };
    return AnswerFailure._(code, text('name'), text('words'));
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'code': code,
    'name': ?name,
    'words': ?words,
  };

  @override
  bool operator ==(Object other) =>
      other is AnswerFailure &&
      other.code == code &&
      other.name == name &&
      other.words == words;

  @override
  int get hashCode => Object.hash(code, name, words);

  /// For logs: neither the name nor the words.
  @override
  String toString() => 'AnswerFailure($code)';
}

/// [json] without the [AnswerFailure]s stored in it, for everything that
/// leaves the device: they hold names a person gave their connections. [json]
/// itself is not changed, and is returned when it holds none.
Object? withoutAnswerFailures(Object? json) {
  if (json is TypedData) return json;
  if (json is List) {
    List<Object?>? next;
    for (var i = 0; i < json.length; i++) {
      final kept = withoutAnswerFailures(json[i]);
      if (identical(kept, json[i])) continue;
      next ??= List<Object?>.of(json);
      next[i] = kept;
    }
    return next ?? json;
  }
  if (json is! Map) return json;
  Map<String, dynamic>? next;
  for (final MapEntry(:key, :value) in json.entries) {
    var kept = withoutAnswerFailures(value);
    if (key == 'error' && kept is Map && kept.containsKey(kAnswerFailureKey)) {
      kept = <String, dynamic>{
        for (final field in kept.entries)
          if (field.key != kAnswerFailureKey) field.key.toString(): field.value,
      };
    }
    if (identical(kept, value)) continue;
    next ??= <String, dynamic>{
      for (final field in json.entries) field.key.toString(): field.value,
    };
    next[key.toString()] = kept;
  }
  return next ?? json;
}
