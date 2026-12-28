import 'package:conduit/l10n/app_localizations.dart';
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

String _capitalized(String line) {
  final first = line.characters.firstOrNull ?? '';
  return first.toUpperCase() + line.substring(first.length);
}
