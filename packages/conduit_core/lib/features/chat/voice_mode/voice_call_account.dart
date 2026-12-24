import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/riverpod.dart';

/// The accounts a chat can be in: Open WebUI's by its session, which a renewed
/// token leaves the same, and the LibreChat one in charge of the chats. Null
/// for one that is not signed in.
typedef ChatAccounts = ({String? openWebUi, String? libreChat});

ChatAccounts chatAccountsNow(Ref ref) {
  final primary = ref.read(primaryAccountProvider);
  return (
    openWebUi: openWebUiSessionKey(
      ref.read(authStateManagerProvider).value?.token,
    ),
    libreChat:
        primary.kind == PrimaryAccountKind.libreChat &&
            ref.read(libreChatSessionProvider).value is! LibreChatNeedsSignIn
        ? primary.id
        : null,
  );
}

String? _accountOf(ChatOwner owner, ChatAccounts accounts) => switch (owner) {
  ChatOwner.device => null,
  ChatOwner.openWebUi => accounts.openWebUi,
  ChatOwner.libreChat => accounts.libreChat,
};

/// A chat the call is in, whose it is, and the account it was then.
typedef _Place = ({Conversation? chat, ChatOwner owner, String? account});

/// Whose a voice call is: the account's of the chat it was started in, or,
/// with no chat yet, of whoever would answer its first words. The chat open
/// now counts too, which an ordinary call's next words go to.
///
/// [look] asks whether that account is still there: at every change of account,
/// before the open chat is left, and as the call starts.
final class VoiceCallAccount {
  /// [chat] is the open chat the call is for; null for a new one, for which
  /// [leaving] is the chat still open until the call opens it. [accounts] are
  /// those there when the call was asked for.
  VoiceCallAccount(
    this._ref, {
    required Conversation? chat,
    required this.onGone,
    ChatAccounts? accounts,
    this._model,
    Conversation? leaving,
  }) : _leaving = leaving?.id {
    _open = _enter(chat, accounts ?? chatAccountsNow(_ref));
    _started = _open;
    _subscriptions = [
      _ref.listen<Conversation?>(
        activeConversationProvider,
        (_, next) => _follow(next),
      ),
      _ref.listen<Object?>(authStateManagerProvider, (_, _) => look()),
      _ref.listen<Object?>(primaryAccountProvider, (_, _) {
        look();
        _followLibreChat();
      }),
      _ref.listen<Object?>(selectedModelProvider, (_, _) => _reread()),
    ];
    _followLibreChat();
  }

  final Ref _ref;
  final void Function() onGone;
  Model? _model;
  String? _leaving;
  late _Place _started;
  late _Place _open;
  var _spoken = false;
  late final List<ProviderSubscription<Object?>> _subscriptions;

  /// Read only while LibreChat is in charge: it loads the saved accounts.
  ProviderSubscription<Object?>? _libreChat;

  void _followLibreChat() {
    if (_libreChat != null ||
        _ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat) {
      return;
    }
    _libreChat = _ref.listen<Object?>(
      libreChatSessionProvider,
      (_, _) => look(),
    );
  }

  /// The model the call was started with, once known.
  set model(Model model) {
    _model = model;
    _reread();
  }

  _Place _enter(Conversation? chat, ChatAccounts accounts) {
    final owner = chat != null
        ? chatOwnerOf(chat)
        : newChatOwner(_ref, _ref.read(selectedModelProvider) ?? _model);
    return (chat: chat, owner: owner, account: _accountOf(owner, accounts));
  }

  /// The model that would answer first in a chat not begun changed.
  void _reread() {
    if (look()) return;
    final now = chatAccountsNow(_ref);
    if (_open.chat == null) _open = _enter(null, now);
    if (_started.chat == null && !_spoken) _started = _enter(null, now);
  }

  void _follow(Conversation? next) {
    if (look() || next != null && next.id == _leaving) return;
    _leaving = null;
    _open = _enter(next, chatAccountsNow(_ref));
    final started = _started.chat;
    if (started != null &&
        next != null &&
        (started.id == next.id ||
            isActiveConversationInPlaceRemap(_ref, started.id, next.id))) {
      _started = _open;
    }
  }

  /// The call's first words are about to go out: they settle whose a call
  /// started in a chat not begun is, whatever model is picked later.
  void speaks() => _spoken = true;

  bool _left(_Place place, ChatAccounts now) =>
      place.account != null && place.account != _accountOf(place.owner, now);

  /// [place] with its account, if that signs in only now.
  _Place _signedIn(_Place place, ChatAccounts now) => (
    chat: place.chat,
    owner: place.owner,
    account: place.account ?? _accountOf(place.owner, now),
  );

  /// Whether the call's account is gone, which [onGone] is then told.
  bool look() {
    final now = chatAccountsNow(_ref);
    if (_left(_started, now) || _left(_open, now)) {
      onGone();
      return true;
    }
    _started = _signedIn(_started, now);
    _open = _signedIn(_open, now);
    return false;
  }

  /// Ends the call if [change], which the user confirmed, ends its chat.
  void leave(AccountChange change) {
    if (accountChangeEndsChat(change, _started.owner) ||
        accountChangeEndsChat(change, _open.owner)) {
      onGone();
    }
  }

  void close() {
    _libreChat?.close();
    for (final subscription in _subscriptions) {
      subscription.close();
    }
  }
}
