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
  chatTooLong(showsWords: true),
  declined(showsWords: true),

  /// Broken, empty or too large.
  unreadable,

  /// `name` is the tool server's.
  toolServer,
  tooManyTools,
  optionsConflict,
  accountBlocked,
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
/// WebUI's own `content`. Kept on the device: a chat push leaves it out
/// ([withoutAnswerFailures]).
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

  AnswerFailure named(String name) => AnswerFailure._(code, name, words);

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

/// [chat], a chat as it is pushed to its Open WebUI server, without the
/// [AnswerFailure]s stored in it: they hold names a person gave their
/// connections, which no server is told. [chat] itself is not changed.
Map<String, dynamic> withoutAnswerFailures(Map<String, dynamic> chat) {
  Object? strip(Object? value) {
    if (value is Map) {
      final error = value['error'];
      final drop = error is Map && error.containsKey(kAnswerFailureKey);
      Map<String, dynamic>? next;
      for (final entry in value.entries) {
        final Object? kept = drop && entry.key == 'error'
            ? <String, dynamic>{
                for (final field in error.entries)
                  if (field.key != kAnswerFailureKey)
                    field.key.toString(): field.value,
              }
            : entry.key == 'versions'
            ? strip(entry.value)
            : entry.value;
        if (identical(kept, entry.value)) continue;
        next ??= <String, dynamic>{
          for (final field in value.entries) field.key.toString(): field.value,
        };
        next[entry.key.toString()] = kept;
      }
      return next ?? value;
    }
    if (value is List) {
      List<Object?>? next;
      for (var i = 0; i < value.length; i++) {
        final kept = strip(value[i]);
        if (identical(kept, value[i])) continue;
        next ??= List<Object?>.of(value);
        next[i] = kept;
      }
      return next ?? value;
    }
    return value;
  }

  final history = chat['history'];
  final messages = history is Map ? history['messages'] : null;
  Map<String, dynamic>? strippedMessages;
  if (messages is Map) {
    for (final entry in messages.entries) {
      final kept = strip(entry.value);
      if (identical(kept, entry.value)) continue;
      strippedMessages ??= <String, dynamic>{
        for (final field in messages.entries) field.key.toString(): field.value,
      };
      strippedMessages[entry.key.toString()] = kept;
    }
  }
  final linear = strip(chat['messages']);
  if (strippedMessages == null && identical(linear, chat['messages'])) {
    return chat;
  }
  return <String, dynamic>{
    ...chat,
    if (chat.containsKey('messages')) 'messages': linear,
    if (strippedMessages != null)
      'history': <String, dynamic>{
        for (final field in (history as Map).entries)
          field.key.toString(): field.value,
        'messages': strippedMessages,
      },
  };
}
