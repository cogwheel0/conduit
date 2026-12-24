import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// How often the user has left each owner's chats behind: a sign-out or switch
/// just confirmed counts, though its server has not answered yet.
final _departuresProvider = NotifierProvider<_Departures, Map<ChatOwner, int>>(
  _Departures.new,
);

class _Departures extends Notifier<Map<ChatOwner, int>> {
  @override
  Map<ChatOwner, int> build() => const {};

  void leave(Iterable<ChatOwner> owners) => state = {
    ...state,
    for (final owner in owners) owner: (state[owner] ?? 0) + 1,
  };
}

/// Ends the voice calls whose account a change the user confirmed is about to
/// leave, those still starting too: at once, as the change can wait seconds
/// for a server first.
final endAccountCallsProvider = Provider<void Function(AccountChange)>(
  (ref) =>
      (change) => ref.read(_departuresProvider.notifier).leave([
        for (final owner in ChatOwner.values)
          if (accountChangeEndsChat(change, owner)) owner,
      ]),
);

/// Ends every voice call, whoever's chat it is in: signing out of everything
/// deletes the chats of all of them.
final endVoiceCallsProvider = Provider<void Function()>(
  (ref) =>
      () => ref.read(_departuresProvider.notifier).leave(ChatOwner.values),
);

/// What each owner's chats are in now: Open WebUI's in a session, which a
/// renewed token leaves the same, LibreChat's in the account in charge of the
/// chats, each until it is left. None for one that is not signed in.
typedef ChatAccounts = Map<ChatOwner, String>;

ChatAccounts chatAccountsNow(T Function<T>(ProviderListenable<T>) read) {
  final primary = read(primaryAccountProvider);
  final left = read(_departuresProvider);
  final session = openWebUiSessionKey(
    read(authStateManagerProvider).value?.token,
  );
  return {
    ChatOwner.device: '${left[ChatOwner.device]}',
    if (session != null)
      ChatOwner.openWebUi: '$session ${left[ChatOwner.openWebUi]}',
    if (primary.kind == PrimaryAccountKind.libreChat &&
        primary.id != null &&
        read(libreChatSessionProvider).value is! LibreChatNeedsSignIn)
      ChatOwner.libreChat: '${primary.id} ${left[ChatOwner.libreChat]}',
  };
}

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
    _open = _enter(chat, accounts ?? chatAccountsNow(_ref.read));
    _started = _open;
    // The container's, not the call's own, which pause while no page shows it.
    _subscriptions = [
      _ref.container.listen<Conversation?>(
        activeConversationProvider,
        (_, next) => _follow(next),
      ),
      _ref.container.listen<Object?>(
        authStateManagerProvider,
        (_, _) => look(),
      ),
      _ref.container.listen<Object?>(primaryAccountProvider, (_, _) {
        look();
        _followLibreChat();
      }),
      _ref.container.listen<Object?>(_departuresProvider, (_, _) => look()),
      _ref.container.listen<Object?>(
        selectedModelProvider,
        (_, _) => _reread(),
      ),
      _ref.container.listen<Object?>(
        temporaryChatEnabledProvider,
        (_, _) => _reread(),
      ),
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
    _libreChat = _ref.container.listen<Object?>(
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
    return (chat: chat, owner: owner, account: accounts[owner]);
  }

  /// What decides whose a chat not begun would be has changed.
  void _reread() {
    if (look()) return;
    final now = chatAccountsNow(_ref.read);
    if (_open.chat == null) _open = _enter(null, now);
    if (_started.chat == null && !_spoken) _started = _enter(null, now);
  }

  void _follow(Conversation? next) {
    if (look() || next != null && next.id == _leaving) return;
    _leaving = null;
    _open = _enter(next, chatAccountsNow(_ref.read));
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
      place.account != null && place.account != now[place.owner];

  /// [place] with its account, if that signs in only now.
  _Place _signedIn(_Place place, ChatAccounts now) => (
    chat: place.chat,
    owner: place.owner,
    account: place.account ?? now[place.owner],
  );

  /// Whether the call's account is gone, which [onGone] is then told.
  bool look() {
    final now = chatAccountsNow(_ref.read);
    if (_left(_started, now) || _left(_open, now)) {
      onGone();
      return true;
    }
    _started = _signedIn(_started, now);
    _open = _signedIn(_open, now);
    return false;
  }

  void close() {
    _libreChat?.close();
    for (final subscription in _subscriptions) {
      subscription.close();
    }
  }
}
