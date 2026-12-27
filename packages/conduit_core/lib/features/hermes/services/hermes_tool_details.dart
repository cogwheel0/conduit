/// What a tool was called with and what it gave, as an answer shows it: the
/// same from its stream and from its stored row, with the connection's secrets
/// and labelled keys taken out.
library;

import 'dart:convert';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

const String kHermesToolArgumentsTitle = 'Arguments';

const int _maxCharacters = 2048;

/// What a tool was called with, [value] as the stream or the stored row has it:
/// the same text from both, as they are told apart by it.
ChatStatusItem? hermesToolArgumentsItem(
  Object? value, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  var arguments = value;
  if (value is String) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map || decoded is List) arguments = decoded;
    } on FormatException {
      // Text of the tool's own.
    }
  }
  return hermesToolResultItem(
    kHermesToolArgumentsTitle,
    arguments,
    sensitiveValues: sensitiveValues,
  );
}

/// A result or an error as the stream tells it, on one line.
ChatStatusItem? hermesToolResultItem(
  String title,
  Object? value, {
  required Iterable<String> sensitiveValues,
}) => _item(
  title,
  value,
  sensitiveValues,
  (raw, secrets) => sanitizeProviderErrorMessage(
    raw,
    fallback: '',
    sensitiveValues: secrets,
    maxCharacters: _maxCharacters,
  ),
);

/// A stored result or error, with its lines.
ChatStatusItem? hermesStoredToolResultItem(
  String title,
  Object? value, {
  required Iterable<String> sensitiveValues,
}) => _item(title, value, sensitiveValues, (raw, secrets) {
  final redacted = redactSecretsAndCredentialLabels(
    raw,
    sensitiveValues: secrets,
  );
  final safe = redacted?.replaceAll(_control, '\u{FFFD}').runes;
  return safe == null ? null : String.fromCharCodes(safe.take(_maxCharacters));
});

final RegExp _control = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]');

ChatStatusItem? _item(
  String title,
  Object? value,
  Iterable<String> sensitiveValues,
  String? Function(String raw, Iterable<String> secrets) redact,
) {
  if (value == null) return null;
  final safe = redact(
    value is String ? value : jsonEncode(value),
    secretsAsSpelled(sensitiveValues),
  );
  if (safe == null || safe.trim().isEmpty) return null;
  return ChatStatusItem(
    title: title,
    snippet: safe,
    presentation: ChatStatusItemPresentation.detail,
  );
}
