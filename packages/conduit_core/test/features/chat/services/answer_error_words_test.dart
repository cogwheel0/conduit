/// The one table that words a reply's error, for the chat and for a voice call.
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_error_words.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

Map<String, dynamic> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

void main() {
  // In German, so that stored English shows.
  final strings = CoreStrings.of('de');
  final german = _json('../../lib/l10n/app_de.arb');
  final file = _json('test/fixtures/transcript/error_wording.json');
  List<Map<String, dynamic>> cases(String key) =>
      (file[key] as List).cast<Map<String, dynamic>>();

  String chat(ChatMessageError error) =>
      answerErrorWords(error, strings, serverWords: true);
  String call(ChatMessageError error) =>
      answerErrorWords(error, strings, serverWords: false);

  for (final testCase in cases('cases')) {
    test(testCase['name'] as String, () {
      final json = testCase['error'] as Map<String, dynamic>;
      final content = json['content'] as String?;
      final relay = json['relay'] as String?;
      final error = ChatMessageError(
        content: content,
        relay: relay == null ? null : TetherRelayFailure.values.byName(relay),
      );
      final (inChat, inCall) = switch (testCase['expected'] as String) {
        'serverText' => (content, strings.answerErrorUnknown),
        'generic' => (strings.answerErrorUnknown, strings.answerErrorUnknown),
        'fileRefused' => () {
          final said = fileRefusalSentence(
            fileRefusalOfStoredText(content)!,
            strings,
          );
          check(said).not((it) => it.equals(content!));
          return (said, said);
        }(),
        final key => (german[key] as String, german[key] as String),
      };
      check(chat(error)).equals(inChat!);
      check(call(error)).equals(inCall);
    });
  }

  for (final failure in cases('failures')) {
    test('says ${failure['code']} of a connection by its name', () {
      final words = failure['words'] as String?;
      final error = ChatMessageError(
        content: 'Stored English.',
        failure: AnswerFailure(
          AnswerErrorCode.parse(failure['code'])!,
          name: 'Home Ollama',
          words: words,
        ),
      );
      String line(String key) => (german[key] as String)
          .replaceAll('{name}', 'Home Ollama')
          .replaceAll('{words}', words ?? '');
      final said = line(failure['key'] as String);
      check(said.contains('Home Ollama')).equals(failure['named'] as bool);
      check(call(error)).equals(said);
      check(chat(error)).equals(
        [said, if (words != null) line('answerErrorServerSays')].join('\n'),
      );
    });
  }

  test('a name at the start gets a capital, whichever letter it is', () {
    for (final (name, start) in [('attic', 'Attic '), ('𐐨ttic', '𐐀ttic ')]) {
      final error = answerErrorFor(
        AnswerErrorCode.refused,
        AnswerSource(AnswerSource.genericKind, name: name),
      );
      check(call(error)).startsWith(start);
    }
  });

  for (final failure in [...cases('failures'), ...cases('savedFailures')]) {
    test('a call says no server\'s words: '
        '${failure['name'] ?? failure['code']}', () {
      final code = AnswerErrorCode.parse(failure['code'])!;
      ChatMessageError error({String? words}) => ChatMessageError(
        content: failure['content'] as String? ?? 'Stored English.',
        failure: AnswerFailure(code, words: words),
      );
      final said = call(error(words: failure['words'] as String?));
      check(chat(error()).split('\n').first).equals(said);
      check(said).equals(call(error()));
    });
  }

  test('a code of a newer version is said in general', () {
    final newer = file['unknownFailure'] as Map<String, dynamic>;
    final error = ChatMessageError(
      content: newer['content'] as String,
      failure: AnswerFailure.fromJson({'code': newer['code']}),
    );
    check(assistantErrorWording(error))
        .equals(AssistantErrorWording.serverText);
    check(chat(error)).equals(error.content!);
    check(call(error)).equals(strings.answerErrorUnknown);
  });

  test('a call names the connection, or the provider in the app\'s own '
      'word', () {
    check(
      call(
        answerErrorFor(
          AnswerErrorCode.refused,
          const AnswerSource(AnswerSource.genericKind),
          words: 'Not today.',
        ),
      ),
    ).equals(strings.answerErrorRefused(strings.answerErrorProvider));
  });
}
