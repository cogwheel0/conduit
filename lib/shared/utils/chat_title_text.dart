import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/models/chat_title.dart';

/// A chat's [title] as the app shows it: "New Chat" in the app's language
/// until the chat has a name, and else [shownChatNameOf].
String chatTitleText(AppLocalizations l10n, String title) =>
    isPlaceholderChatTitle(title) ? l10n.newChat : shownChatNameOf(title);
