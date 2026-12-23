import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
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

  /// What refused it; null while its send still waits.
  Object? refusal;
}

/// The edits that were not taken yet. A refused one waits here for its
/// message to show, which opens it for editing with its words.
final unsentEditsProvider = NotifierProvider<UnsentEdits, List<UnsentEdit>>(
  UnsentEdits.new,
);

class UnsentEdits extends Notifier<List<UnsentEdit>> {
  @override
  List<UnsentEdit> build() {
    // Another session's words are nobody's here.
    ref.watch(openWebUiAuthSessionEpochProvider);
    return const [];
  }

  /// [messageId]'s edit to [words] in the chat that is open, in place of an
  /// earlier one.
  UnsentEdit begin(String messageId, String words) {
    end(messageId);
    final edit = UnsentEdit._(messageId, words, captureChatSendOwner(ref));
    state = [...state, edit];
    return edit;
  }

  /// Keeps the words for the message, unless the edit was ended meanwhile.
  void refuse(UnsentEdit edit, Object refusal) {
    if (!state.contains(edit)) return;
    edit.refusal = refusal;
    state = [...state];
  }

  /// The refused edit of [messageId] in the chat that is open.
  UnsentEdit? refused(String messageId) => state
      .where((edit) => edit.refusal != null && _isOf(edit, messageId))
      .firstOrNull;

  /// The chat has it, or its words are in the message's editor.
  void done(UnsentEdit edit) => state = [...state]..remove(edit);

  /// The user gave up [messageId]'s edit in the chat that is open.
  void end(String messageId) {
    if (!state.any((edit) => _isOf(edit, messageId))) return;
    state = [
      for (final edit in state)
        if (!_isOf(edit, messageId)) edit,
    ];
  }

  bool _isOf(UnsentEdit edit, String messageId) =>
      edit.messageId == messageId && chatSendOwnerIsCurrent(ref, edit._owner);
}
