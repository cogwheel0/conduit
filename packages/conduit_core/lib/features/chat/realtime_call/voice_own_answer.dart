/// Whether a realtime call says that its voice answered by itself.
library;

import 'small_talk.dart';

/// Whether [reply], which the voice gave to [asked] without asking the chat's
/// model, is worth a line that says so.
///
/// Every voice is told to handle a few things alone: greetings and thanks, a
/// brief question back, and repeating an answer it was given ([lastAnswer]).
/// A line under those would teach people not to read it. Anything else gets
/// it, whatever the reply claims: the line is true either way.
bool voiceAnsweredAlone({
  required String asked,
  required String reply,
  required String lastAnswer,
}) =>
    spokenWords(asked).isNotEmpty &&
    spokenWords(reply).isNotEmpty &&
    !isSmallTalk(asked) &&
    !_onlyAsksBack.hasMatch(reply.trim()) &&
    !_repeats(reply, lastAnswer);

/// One question and no second part: "Done, anything else?" claims something.
final _onlyAsksBack = RegExp(r'^(?!.* - )[^.!?…,;:—–。！？，、；：؟]+[?？؟]$');

bool _repeats(String reply, String answer) {
  final given = ' ${spokenWords(answer)} ';
  return reply
      .split(RegExp(r'[.!?…。！？؟\n]'))
      .map(spokenWords)
      .where((words) => words.isNotEmpty)
      .every((words) => given.contains(' $words '));
}
