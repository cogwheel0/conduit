import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/features/chat/services/tailscale_held_answer.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerErrorSentence;
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;
import 'package:conduit_core/services/server_said.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

/// The app's [sentence] for what did not work, with what the server said on a
/// line of its own. Plain text wherever it goes: a server's words are never
/// markdown or a link.
String withServerSaid(
  AppLocalizations l10n,
  String sentence,
  ServerSaid? said,
) => [
  sentence,
  if (said != null) l10n.answerErrorServerSays(said.name, said.words),
  // It may start with a word ("the provider") in place of a name.
].map(_capitalized).join('\n');

/// [withServerSaid] for a LibreChat request that failed with [error]: the app's
/// own sentence for why, as an answer's error has it, takes the place of
/// [sentence]. [aMessage] as in [refusalCode].
String libreChatRefusalSentence(
  AppLocalizations l10n,
  String sentence,
  Object error, {
  required bool aMessage,
}) => withServerSaid(
  l10n,
  tailscaleHeldAnswerText(l10n, error) ??
      switch (refusalCode(error, aMessage: aMessage)) {
        AnswerErrorCode.httpsOnly when !aMessage =>
          l10n.serverTakesChangesHttpsOnly,
        final code? => answerErrorSentence(
          code,
          strings: CoreStrings.of(l10n.localeName),
          kind: 'LibreChat',
        ),
        null => sentence,
      },
  serverSaid(error),
);

String _capitalized(String line) {
  final first = line.characters.firstOrNull ?? '';
  return first.toUpperCase() + line.substring(first.length);
}
