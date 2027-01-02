import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show isAnswerOfHermes;
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show HermesLineQuestion, hermesLineQuestion;

/// More answers than these, or a longer one, are typed: the list under the
/// question has them all.
const int kMaxHermesAnswerChoices = 10;
const int kMaxHermesAnswerChoiceLength = 80;

/// The question the last answer of a chat asks, [text] as Hermes wrote it, that
/// a tap can answer; null where there is none. The tap sends the answer's words
/// as the user's own message. Of several, the ones chosen go in one
/// ([hermesAnswersChosen]).
///
/// [isLast] says that no message follows, [waiting] that one waits to be sent,
/// asked only where there is a question: either answers it. [finished] is the
/// answer that is shown.
HermesLineQuestion? hermesQuestionToAnswer(
  String text, {
  required String? chatId,
  required String? model,
  required bool isLast,
  required bool finished,
  required bool readOnly,
  required bool Function() waiting,
}) {
  if (!isLast || !finished || readOnly) return null;
  if (!isAnswerOfHermes(chatId, model)) return null;
  final question = hermesLineQuestion(text);
  if (question == null || waiting()) return null;
  final options = question.options.toSet().toList();
  return options.length > kMaxHermesAnswerChoices || !options.every(_isPlain)
      ? null
      : (options: options, danger: question.danger, several: question.several);
}

/// The message that answers with [chosen] of [options]: in the order they were asked
/// in, a line each, as any other sign can be in their words.
String hermesAnswersChosen(List<String> options, Set<String> chosen) =>
    options.where(chosen.contains).join('\n');

/// Whether [words], a model's, can be sent for the user by a tap: short, all of
/// it seen, and nothing Hermes would run or read a file for (`/model`,
/// `@file:`).
bool _isPlain(String words) =>
    words.length <= kMaxHermesAnswerChoiceLength &&
    undisguisedName(words) == words &&
    !_unseen.hasMatch(words) &&
    !_command.hasMatch(words);

final _unseen = RegExp(
  r'[\u00AD\u180E\u200B\u2060-\u2064\uFEFF\u{E0000}-\u{E0FFF}]',
  unicode: true,
);
final _command = RegExp(r'^\s*[/!]|(?<!\w)@\w');
