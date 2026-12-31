import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart'
    show giveUpRefusedEdit;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatSessionHandleProvider;
import 'package:conduit_core/providers/account_change_chats.dart'
    show ChatOwner, chatOwnerOf;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// An edit of a message from its Save until the chat has it for good. Its
/// words are nowhere else: a resend takes the message off the page, and its
/// editor with it.
final class UnsentEdit {
  UnsentEdit._(this.messageId, this.words, this._owner);

  final String messageId;
  final String words;

  /// The account, its session and the chat the words were typed in.
  final ChatSendOwner _owner;

  /// Whether its chat is no account's, and so outlives the end of any session.
  bool get _isOfNoSession =>
      chatOwnerOf(_owner.chat.conversation) == ChatOwner.device;

  /// What refused it; null while its send still waits.
  Object? refusal;

  /// The user was told of the refusal.
  bool told = false;

  /// It is in the chat with its answer's place: its message is an ordinary one
  /// again. In a Hermes chat that is the message it was made in.
  bool shown = false;

  /// The user gave it up: a send still waiting goes nowhere.
  bool cancelled = false;
}

/// The edit held for a message of the chat that is open, by the message's id,
/// and what refused it. Null in any other chat, account or session.
final unsentEditProvider = Provider.autoDispose
    .family<({UnsentEdit edit, Object? refusal, bool shown})?, String>((
      ref,
      messageId,
    ) {
      if (ref.watch(unsentEditsProvider).isEmpty) return null;
      ref.watch(activeConversationProvider);
      final edit = ref.read(unsentEditsProvider.notifier)._heldFor(messageId);
      return edit == null
          ? null
          : (edit: edit, refusal: edit.refusal, shown: edit.shown);
    });

/// The edits that were not taken yet. A refused one stays until it is saved
/// again or cancelled: its message shows it in its editor meanwhile, and the
/// same message of a fork does not.
final unsentEditsProvider = NotifierProvider<UnsentEdits, List<UnsentEdit>>(
  UnsentEdits.new,
);

class UnsentEdits extends Notifier<List<UnsentEdit>> {
  @override
  List<UnsentEdit> build() {
    // Another session's words are nobody's here, but for those of a chat that
    // depends on none.
    ref.watch(openWebUiAuthSessionEpochProvider);
    if (ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      ref.watch(libreChatSessionHandleProvider);
    }
    return [
      for (final edit in stateOrNull ?? const <UnsentEdit>[])
        if (edit._isOfNoSession) edit,
    ];
  }

  /// Holds [messageId]'s edit to [words] in the chat that is open, in place
  /// of a refused one. Null while an earlier one is on its way: sent too, it
  /// would find its message gone, and its words with it.
  UnsentEdit? begin(String messageId, String words) {
    final held = _heldFor(messageId);
    if (held != null && held.refusal == null) return null;
    final edit = UnsentEdit._(messageId, words, captureChatSendOwner(ref));
    state = [
      for (final other in state)
        if (other != held) other,
      edit,
    ];
    return edit;
  }

  /// Keeps the words for the message, unless the edit was ended meanwhile.
  void refuse(UnsentEdit edit, Object refusal) {
    if (!state.contains(edit)) return;
    edit
      ..refusal = refusal
      ..shown = false;
    state = [...state];
  }

  void show(UnsentEdit edit) {
    if (!state.contains(edit)) return;
    edit.shown = true;
    state = [...state];
  }

  /// The chat has it.
  void done(UnsentEdit edit) => state = [...state]..remove(edit);

  /// The user gave up [messageId]'s edit in the chat that is open. One that is
  /// shown is the chat's: Stop ends its answer.
  void cancel(String messageId) {
    final edit = _heldFor(messageId);
    if (edit == null || edit.shown) return;
    if (edit.refusal != null) giveUpRefusedEdit(ref, messageId);
    edit.cancelled = true;
    done(edit);
  }

  UnsentEdit? _heldFor(String messageId) => state
      .where(
        (edit) =>
            edit.messageId == messageId &&
            chatSendChatIsOpen(ref, edit._owner),
      )
      .firstOrNull;
}
