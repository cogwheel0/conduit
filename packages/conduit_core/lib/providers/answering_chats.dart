import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart'
    show openWebUiQuestionChatIdsProvider;
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// The chats a turn this process runs is answering in, by the scoped id the
/// chat list matches ([conversationIsAmong]): a Direct or Apple reply, or a
/// Hermes one. Several turns can answer in one chat (a comparison), so each
/// [AnsweringHereHold] counts.
final answeringHereChatsProvider =
    NotifierProvider<AnsweringHereChats, Set<String>>(AnsweringHereChats.new);

class AnsweringHereChats extends Notifier<Set<String>> {
  final Map<String, int> _holds = <String, int>{};

  @override
  Set<String> build() => {..._holds.keys};

  /// Lists [chat] until the returned hold is released.
  AnsweringHereHold hold(String chat) {
    _add(chat);
    return AnsweringHereHold._(this, chat);
  }

  void _add(String chat) {
    final count = _holds[chat] ?? 0;
    _holds[chat] = count + 1;
    if (count == 0 && ref.mounted) state = {...state, chat};
  }

  void _remove(String chat) {
    final count = _holds[chat];
    if (count == null) return;
    if (count > 1) {
      _holds[chat] = count - 1;
      return;
    }
    _holds.remove(chat);
    if (ref.mounted) state = {...state}..remove(chat);
  }
}

/// One turn's place in [answeringHereChatsProvider].
final class AnsweringHereHold {
  AnsweringHereHold._(this._chats, this._chat);

  final AnsweringHereChats _chats;
  String _chat;
  bool _released = false;

  /// The turn's chat got another id (a new chat stored, or moved to the
  /// server's id).
  void moveTo(String chat) {
    if (_released || chat == _chat) return;
    _chats._add(chat);
    _chats._remove(_chat);
    _chat = chat;
  }

  /// Releasing twice is a no-op.
  void release() {
    if (_released) return;
    _released = true;
    _chats._remove(_chat);
  }
}

/// Holds [chat] in [answeringHereChatsProvider] for a turn [ref] runs.
AnsweringHereHold holdAnsweringChat(dynamic ref, String chat) =>
    (ref.read(answeringHereChatsProvider.notifier) as AnsweringHereChats)
        .hold(chat);

String _libreChatScoped(String id) =>
    ChatStorageIdentity(rawId: id, storage: ChatStorageKind.libreChat).scopedId;

/// Every chat a chat list shows as answering, matched with
/// [conversationIsAmong]: Open WebUI's ([activeChatIdsProvider], but for
/// [onlyTasksChatIdsProvider]), a
/// LibreChat reply this session runs or its server lists, and the turns this
/// process runs for Direct, Apple and Hermes.
///
/// Those others stay out of [activeChatIdsProvider]: it is Open WebUI's
/// listing, replaced whole by the server's on reconnect and emptied with its
/// socket, and its readers ask Open WebUI about the chats in it.
final answeringChatIdsProvider = Provider<Set<String>>((ref) {
  final libreChat = <String>{
    ...ref.watch(libreChatActiveGenerationsProvider),
    ...ref.watch(libreChatServerAnsweringProvider),
  };
  return <String>{
    ...ref
        .watch(activeChatIdsProvider)
        .difference(ref.watch(onlyTasksChatIdsProvider)),
    ...ref.watch(answeringHereChatsProvider),
    for (final id in libreChat) _libreChatScoped(id),
  };
});

/// The chats of windows an Open WebUI question waits in: one asked over the
/// live connection (a confirmation, `ask_user`, a form), which the server
/// does not report, or one saved in the answer of a chat that is followed: a
/// saved one otherwise waits by the server's word. A host that shows several
/// chats says so; the app's own page has [openWebUiQuestionChatIdsProvider],
/// and a chat both name is one.
final windowPromptChatIdsProvider =
    NotifierProvider<WindowPromptChatIds, Set<String>>(WindowPromptChatIds.new);

class WindowPromptChatIds extends Notifier<Set<String>> {
  @override
  Set<String> build() => const <String>{};

  void replace(Set<String> chatIds) {
    // Told once the refresh is over, the app can be gone.
    if (!ref.mounted) return;
    if (chatIds.length != state.length || !state.containsAll(chatIds)) {
      state = chatIds;
    }
  }
}

/// Every chat a chat list shows waiting for the user to approve a tool call
/// or answer it: an Open WebUI chat as its server reports it (a call paused
/// in the stored answer), one an MCP server's form waits in (which the
/// server does not report: the app keeps it, [openWebUiWaitingFormsProvider]),
/// one a question of Open WebUI waits in on the app's own page, left or open
/// ([openWebUiQuestionChatIdsProvider]), one a question waits in in a window's
/// chat, which that leaves out ([windowPromptChatIdsProvider]),
/// and a LibreChat reply this session runs that paused on one. A Direct or
/// Apple approval is not listed.
final awaitingApprovalChatIdsProvider = Provider<Set<String>>((ref) {
  return <String>{
    ...ref.watch(pendingApprovalChatIdsProvider),
    ...ref.watch(openWebUiWaitingFormsProvider).keys,
    ...ref.watch(openWebUiQuestionChatIdsProvider),
    ...ref.watch(windowPromptChatIdsProvider),
    for (final id in ref.watch(libreChatAwaitingApprovalProvider))
      _libreChatScoped(id),
  };
});
