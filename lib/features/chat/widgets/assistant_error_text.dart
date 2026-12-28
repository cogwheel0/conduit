import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/services/answer_error_words.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';

/// What an assistant reply's error banner says, in [l10n]'s language. Plain
/// text wherever it goes: a server's words are never markdown or a link.
String assistantErrorText(AppLocalizations l10n, ChatMessageError error) =>
    answerErrorWords(
      error,
      CoreStrings.of(l10n.localeName),
      serverWords: true,
    );
