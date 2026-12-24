import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/riverpod.dart';

/// Whose a voice call is: the owner's of the chat it was started in, or, with
/// no chat yet, of whoever would answer its first words. Calls [onGone] once
/// that account goes, by the rule that closes its chats
/// ([accountChangeEndsChat]). So does the account of the chat open now, which
/// an ordinary call's next words would go to.
final class VoiceCallAccount {
  /// [chat] is the open chat the call is for; null for a new one, for which
  /// [leaving] is the chat still open until the call opens it.
  VoiceCallAccount(
    this._ref, {
    required Conversation? chat,
    required this.onGone,
    this.model,
    Conversation? leaving,
  }) : _chat = chat,
       _open = chat,
       _leaving = leaving?.id {
    _subscriptions = [
      _ref.listen<Conversation?>(
        activeConversationProvider,
        (_, next) => _follow(next),
      ),
      // Cleared as the account's chats close, and before the open one does.
      _ref.listen<String?>(openWebUiCertifiedDatabaseServerProvider, (
        was,
        now,
      ) {
        if (was != null && was != now) leave(AccountChange.openWebUiSession);
      }),
      _ref.listen<PrimaryAccountRef>(primaryAccountProvider, (was, now) {
        if (was != null && was.id != null && was != now) {
          leave(AccountChange.chatsAccount);
        }
      }),
      if (_ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat)
        _ref.listen<AsyncValue<LibreChatSessionState>>(
          libreChatSessionProvider,
          (_, next) {
            if (next.value is LibreChatNeedsSignIn) {
              leave(AccountChange.chatsAccount);
            }
          },
        ),
    ];
  }

  final Ref _ref;
  final void Function() onGone;

  /// The model the call was started with, once known.
  Model? model;

  Conversation? _chat;
  Conversation? _open;
  String? _leaving;
  late final List<ProviderSubscription<Object?>> _subscriptions;

  void _follow(Conversation? next) {
    if (next != null && next.id == _leaving) return;
    _leaving = null;
    final chat = _chat;
    if (next != null &&
        (chat == null ||
            chat.id == next.id ||
            isActiveConversationInPlaceRemap(_ref, chat.id, next.id))) {
      _chat = next;
    }
    _open = next;
  }

  ChatOwner _ownerOf(Conversation? chat) => chat != null
      ? chatOwnerOf(chat)
      : newChatOwner(
          _ref.read(selectedModelProvider) ?? model,
          libreChat:
              _ref.read(primaryAccountKindProvider) ==
              PrimaryAccountKind.libreChat,
        );

  /// Ends the call if [change] ends its chat.
  void leave(AccountChange change) {
    if (accountChangeEndsChat(change, _ownerOf(_chat)) ||
        accountChangeEndsChat(change, _ownerOf(_open))) {
      onGone();
    }
  }

  void close() {
    for (final subscription in _subscriptions) {
      subscription.close();
    }
  }
}
