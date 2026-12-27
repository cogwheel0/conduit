import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/assistant_error_text.dart';
import 'package:conduit/l10n/app_localizations_de.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

/// The core's shared cases (`failures` in error_wording.json), in German, so
/// that stored English shows.
void main() {
  final l10n = AppLocalizationsDe();
  final file = _json(
    'packages/conduit_core/test/fixtures/transcript/error_wording.json',
  );
  final german = _json('lib/l10n/app_de.arb');

  /// The line of [key]: a name at its start with a capital.
  String line(String key, [String words = '']) {
    final text = (german[key] as String).replaceAll('{words}', words);
    return text.startsWith('{name}')
        ? text.replaceFirst('{name}', 'Home Ollama')
        : text.replaceAll('{name}', 'home Ollama');
  }

  for (final failure
      in (file['failures'] as List).cast<Map<String, dynamic>>()) {
    test('says ${failure['code']}', () {
      final words = failure['words'] as String?;
      check(
        assistantErrorText(
          l10n,
          ChatMessageError(
            content: 'Stored English.',
            failure: AnswerFailure(
              AnswerErrorCode.parse(failure['code'] as String)!,
              name: 'home Ollama',
              words: words,
            ),
          ),
        ),
      ).equals(
        [
          line(failure['key'] as String),
          if (words != null) line('answerErrorServerSays', words),
        ].join('\n'),
      );
    });
  }

  for (final saved
      in (file['savedFailures'] as List).cast<Map<String, dynamic>>()) {
    test('read without its account: ${saved['name']}', () {
      final said = assistantErrorText(
        l10n,
        ChatMessageError(
          content: saved['content'] as String,
          failure: AnswerFailure(
            AnswerErrorCode.parse(saved['code'] as String)!,
          ),
        ),
      ).split('\n');
      final words = saved['words'] as String?;
      check(said.skip(1)).deepEquals([
        if (words != null)
          l10n.answerErrorServerSays('Open WebUI', words),
      ]);
    });
  }

  test('an answer without a code this version knows keeps its text', () {
    final newer = file['unknownFailure'] as Map<String, dynamic>;
    final content = newer['content'] as String;
    for (final failure in [
      null,
      AnswerFailure.fromJson({'code': newer['code'], 'name': 'Home Ollama'}),
    ]) {
      check(
        assistantErrorText(
          l10n,
          ChatMessageError(content: content, failure: failure),
        ),
      ).equals(content);
    }
  });

  test('names a provider of no known kind in the app\'s own word', () {
    final error = answerErrorFor(
      AnswerErrorCode.unreachable,
      const AnswerSource(AnswerSource.genericKind),
    );
    check(assistantErrorText(l10n, error)).startsWith('„Anbieter“ ');
    check(assistantErrorText(AppLocalizationsEn(), error))
        .startsWith('The provider ');
  });

  test('shows no key in the words of a copy read without its account', () {
    final error = ChatMessageError(
      content: 'Refused.',
      failure: AnswerFailure(
        AnswerErrorCode.refused,
        words: 'No model for sk-abcDEF1234567890.',
      ),
    );
    check(assistantErrorText(l10n, error))
      ..startsWith('Open WebUI ')
      ..contains('No model for [REDACTED]')
      ..not((it) => it.contains('sk-abc'));
  });
}
