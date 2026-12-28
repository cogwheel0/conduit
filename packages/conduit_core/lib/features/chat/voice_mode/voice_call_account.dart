import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// How often the user has left an owner's chats behind, and whether the last
/// time [deletes] them on this device, as a sign-out does.
typedef _Departure = ({int times, bool deletes});

/// How often the user has left each owner's chats behind: a sign-out or switch
/// just confirmed counts, though its server has not answered yet.
final _departuresProvider =
    NotifierProvider<_Departures, Map<ChatOwner, _Departure>>(_Departures.new);

class _Departures extends Notifier<Map<ChatOwner, _Departure>> {
  @override
  Map<ChatOwner, _Departure> build() => const {};

  void leave(Iterable<ChatOwner> owners, {required bool deletes}) => state = {
    ...state,
    for (final owner in owners)
      owner: (times: (state[owner]?.times ?? 0) + 1, deletes: deletes),
  };
}

/// How many sign-outs of everything are under way: no call begins meanwhile.
final _signingOutOfAllProvider = NotifierProvider<_SigningOutOfAll, int>(
  _SigningOutOfAll.new,
);

class _SigningOutOfAll extends Notifier<int> {
  @override
  int build() => 0;

  void until(Future<void> over) {
    state++;
    over.whenComplete(() {
      if (ref.mounted) state--;
    }).ignore();
  }
}

/// Ends the voice calls whose account a change the user confirmed is about to
/// leave, those still starting too: at once, as the change can wait seconds
/// for a server first. With `deletes`, what this device has of the account goes
/// with it.
final endAccountCallsProvider =
    Provider<void Function(AccountChange, {bool deletes})>(
      (ref) =>
          (change, {deletes = false}) =>
              ref.read(_departuresProvider.notifier).leave([
                for (final owner in ChatOwner.values)
                  if (accountChangeEndsChat(change, owner)) owner,
              ], deletes: deletes),
    );

/// What calls that are over still hand to the queues of their chats.
final callWordsHandedOverProvider = Provider<Set<Future<void>>>((_) => {});

/// Ends every voice call, whoever's chat it is in: signing out of everything
/// deletes the chats of all of them. One started before that is [over] ends
/// too.
final endVoiceCallsProvider = Provider<void Function({Future<void>? over})>(
  (ref) => ({over}) {
    if (over != null) ref.read(_signingOutOfAllProvider.notifier).until(over);
    ref
        .read(_departuresProvider.notifier)
        .leave(ChatOwner.values, deletes: true);
  },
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
    ChatOwner.device: '${left[ChatOwner.device]?.times}',
    if (session != null)
      ChatOwner.openWebUi: '$session ${left[ChatOwner.openWebUi]?.times}',
    if (primary.kind == PrimaryAccountKind.libreChat &&
        primary.id != null &&
        read(libreChatSessionProvider).value is! LibreChatNeedsSignIn)
      ChatOwner.libreChat: '${primary.id} ${left[ChatOwner.libreChat]?.times}',
  };
}

/// A chat the call is in, whose it is, and the account it was then.
typedef _Place = ({Conversation? chat, ChatOwner owner, String? account});

/// Whose a voice call is: the account's of the chat it was started in, or,
/// with no chat yet, of whoever would answer its first words. The chat open
/// now counts too, which an ordinary call's next words go to, and every account
/// words of the call have gone to.
///
/// Every kind of call asks here, and only here. [look] asks whether the
/// accounts are still there: at every change of one, before the open chat is
/// left, and as the call starts. [speaks] asks before words go out, and
/// [isGone] before anything else the call was told is stored.
final class VoiceCallAccount {
  /// [chat] is the open chat the call is for; null for a new one, for which
  /// [leaving] is the chat still open until the call opens it. [accounts] are
  /// those there when the call was asked for. [temporary] says whether a new
  /// chat is, where the caller chose it; null reads the open page's switch.
  VoiceCallAccount(
    this._ref, {
    required Conversation? chat,
    required this.onGone,
    ChatAccounts? accounts,
    this._model,
    this._temporary,
    Conversation? leaving,
  }) : _leaving = leaving?.id,
       _leftBefore = _ref.read(_departuresProvider) {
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
        _signingOutOfAllProvider,
        (_, _) => look(),
      ),
      // Known late, it can make a new Direct chat the account's. Not known for
      // a moment, it takes none away: a session that ended ends the call.
      _ref.container.listen<bool>(isAuthenticatedProvider2, (_, signedIn) {
        if (signedIn) _reread();
      }),
      _ref.container.listen<DirectHistoryPolicy>(
        directHistoryPolicyProvider,
        (_, now) => _syncChanged(on: now != DirectHistoryPolicy.localOnly),
      ),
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

  /// What the call began after.
  final Map<ChatOwner, _Departure> _leftBefore;
  final _atGone = <void Function({required bool deleted})>[];
  Model? _model;
  final bool? _temporary;
  String? _leaving;
  late _Place _started;
  late _Place _open;

  /// The accounts the call's words have gone to; null while not signed in.
  final _said = <ChatOwner, String?>{};
  var _gone = false;
  var _closed = false;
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
        : newChatOwner(
            _ref,
            _ref.read(selectedModelProvider) ?? _model,
            temporary: _temporary,
          );
    return (chat: chat, owner: owner, account: accounts[owner]);
  }

  /// What decides whose a chat not begun would be has changed.
  void _reread() {
    if (look()) return;
    final now = chatAccountsNow(_ref.read);
    if (_open.chat == null) _open = _enter(null, now);
    if (_started.chat == null && _said.isEmpty) _started = _enter(null, now);
  }

  /// Switched off, a chat of the account's with a model of this device is not
  /// to take the call's next words.
  void _syncChanged({required bool on}) {
    final model = _ref.read(selectedModelProvider) ?? _model;
    if (!on &&
        _open.owner == ChatOwner.openWebUi &&
        directBindingOf(model)?.source == DirectModelSource.device) {
      _end();
    } else {
      _reread();
    }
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

  /// Asked before words of the call go out to the open chat: false when they
  /// must not, as an account of the call is gone. The first ones settle whose a
  /// call started in a chat not begun is, whatever model is picked later.
  bool speaks() {
    if (look()) return false;
    if (_started.chat == null && _said.isEmpty) _started = _open;
    _said[_open.owner] = _open.account;
    return true;
  }

  /// Whether an account of the call is gone, also once the call has ended.
  bool get isGone => _gone || _leftOne(chatAccountsNow(_ref.read));

  bool _leftOne(ChatAccounts now) =>
      _ref.read(_signingOutOfAllProvider) > 0 ||
      _left(_started, now) ||
      _left(_open, now) ||
      _said.entries.any(
        (said) => said.value != null && said.value != now[said.key],
      );

  bool _left(_Place place, ChatAccounts now) =>
      place.account != null && place.account != now[place.owner];

  /// [place] with its account, if that signs in only now.
  _Place _signedIn(_Place place, ChatAccounts now) => (
    chat: place.chat,
    owner: place.owner,
    account: place.account ?? now[place.owner],
  );

  /// Whether an account of the call is gone, which [onGone] is then told.
  bool look() {
    final now = chatAccountsNow(_ref.read);
    if (_gone || _leftOne(now)) {
      _end();
      return true;
    }
    _started = _signedIn(_started, now);
    _open = _signedIn(_open, now);
    _said.updateAll((owner, account) => account ?? now[owner]);
    return false;
  }

  /// The call's chat closes, and it can say nothing more there: as good as its
  /// account going.
  void leave() => _end();

  void _end() {
    if (_gone) return;
    _gone = true;
    if (_closed) return;
    final left = _ref.read(_departuresProvider);
    final owner = _open.owner;
    final deleted =
        _ref.read(_signingOutOfAllProvider) > 0 ||
        left[owner]?.times != _leftBefore[owner]?.times &&
            (left[owner]?.deletes ?? false);
    // First, as the end of the call lets go of what it still had.
    for (final told in _atGone) {
      told(deleted: deleted);
    }
    onGone();
  }

  /// [told] is called as an account of the call goes, before its storage
  /// closes: with `deleted` when what it had on this device goes, too.
  void atGone(void Function({required bool deleted}) told) => _atGone.add(told);

  void close() {
    _closed = true;
    _libreChat?.close();
    for (final subscription in _subscriptions) {
      subscription.close();
    }
  }
}
