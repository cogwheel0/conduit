import 'package:riverpod/riverpod.dart';

/// What a chat's server takes its time for.
enum ChatAction { copy, undo, title, save }

/// What servers are doing now with chats and Hermes sessions, each with the account or
/// connection it was asked in, whose ids are its own: a second press for the same
/// does nothing.
final chatActionsUnderWayProvider =
    Provider<Set<(Object owner, ChatAction action, String id)>>((_) => {});
