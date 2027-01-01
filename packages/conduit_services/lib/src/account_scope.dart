import 'dart:async';

import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider, currentUserProvider2;
import 'package:conduit_core/models/openwebui_registry.dart'
    show openWebUiServerIdentityUrl;
import 'package:conduit_core/persistence/account_scoped_preferences.dart'
    show currentPreferenceAccountId;
import 'package:conduit_core/providers/app_providers.dart'
    show currentChatId;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeServerProvider,
        demoIsOn,
        demoRunProvider,
        openWebUiAuthSessionEpochProvider,
        reviewerModeProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// Counts account changes in this daemon: the account in charge, or the
/// Open WebUI session behind it, changing. A request that waited across a
/// change and back (A, then B, then A again) sees a newer count, though
/// the account in charge reads the same.
final accountSwitchCountProvider = NotifierProvider<AccountSwitchCount, int>(
  AccountSwitchCount.new,
);

final class AccountSwitchCount extends Notifier<int> {
  @override
  int build() {
    void changed(Object? _, Object? _) => state++;
    ref
      ..listen<PrimaryAccountRef>(primaryAccountProvider, changed)
      ..listen<Object>(openWebUiAuthSessionEpochProvider, changed);
    return 0;
  }
}

/// The account a request began under, captured at its entry before its
/// first wait, and the one check every commit point of that request goes
/// through: a write, a switch, a turn started, an answer with data.
///
/// It holds every sign of who is in charge -- the primary account, the Open
/// WebUI session, the account the settings are read for -- and the count of
/// account changes. Any of them moving means another account (or another
/// session of it) is in charge than the one the request was made for.
final class AccountScope {
  AccountScope._(
    this._container, {
    required this.primary,
    required Object? session,
    required this.preferenceAccount,
    required String? user,
    required String? server,
    required int switches,
    required int? demo,
  }) : _session = session,
       _user = user,
       _server = server,
       _switches = switches,
       _demo = demo;

  /// Who is in charge now.
  factory AccountScope.capture(ProviderContainer container) => AccountScope._(
    container,
    primary: _read(() => container.read(primaryAccountProvider)),
    session: _read(() => container.read(openWebUiAuthSessionEpochProvider)),
    preferenceAccount: currentPreferenceAccountId(),
    user: _read(() => container.read(currentUserProvider2))?.id,
    server: _serverAddress(container),
    switches: _read(() => container.read(accountSwitchCountProvider)) ?? 0,
    demo: _demoShown(container),
  );

  final ProviderContainer _container;

  /// The account in charge when the request began (null when it could not
  /// be read).
  final PrimaryAccountRef? primary;

  /// The account the request's settings and notes belong to.
  final String? preferenceAccount;

  final Object? _session;
  final String? _user;

  /// The address of the server in charge, in its comparable form
  /// ([openWebUiServerIdentityUrl]); null when none could be read.
  final String? _server;
  final int _switches;

  /// Which demo was shown over the account; null outside one.
  final int? _demo;

  /// Who the account is, apart from its session: the server's address (in
  /// its comparable form), the primary account, the account its settings
  /// belong to, and the signed-in user. A renewed token or a rebuilt client
  /// of that account keeps it; another user, or another server, does not --
  /// a saved server whose address changed in place included (it keeps its
  /// id but may reach another server, with the same user id there).
  Object get identity => (_server, primary, preferenceAccount, _user);

  /// Whose a chat's choices are: the account's ([identity]), or those of the demo
  /// shown over it, which end with it.
  Object get chooser => (identity, _demo);

  /// Which account it is, whoever is signed in to it: [identity] without
  /// the user, which a sign-in renewing, or one not yet validated, leaves
  /// unknown for a while.
  Object get account => (_server, primary, preferenceAccount);

  /// [isSameAccount], once that can be told: while this account is in
  /// charge with its user unknown and a sign-in of it under way (its session
  /// renewing, or its user not yet validated), it waits. Any change to who
  /// is in charge ends the wait -- a user known, the account signed out or
  /// its session ended, another account or server address in charge -- and
  /// the answer is [isSameAccount] then. Never waits for a request begun
  /// with no user.
  ///
  /// [stop] ends the wait early (its caller has stopped): the watches close
  /// and the answer is false.
  Future<bool> sameAccountOnceKnown({Future<void>? stop}) async {
    if (_user == null) return isCurrent;
    if (_signingIn()) {
      final changed = Completer<void>();
      var stopped = false;
      unawaited(
        stop?.then((_) {
          stopped = true;
          if (!changed.isCompleted) changed.complete();
        }),
      );
      void check(Object? _, Object? _) {
        // Read first: reading can notify this listener again.
        if (_signingIn() || changed.isCompleted) return;
        changed.complete();
      }

      final watches = <ProviderSubscription<Object?>>[];
      void watch(ProviderListenable<Object?> signal) {
        try {
          watches.add(_container.listen<Object?>(signal, check));
        } on Object {
          // A sign the container cannot give (a test's container without
          // it) never changes: nothing to watch.
        }
      }

      try {
        watch(currentUserProvider2);
        watch(accountSwitchCountProvider);
        watch(authStatusProvider);
        // As [_serverAddress] reads it: never started by a wait.
        if (_container.read(activeServerProvider.exists)) {
          watch(activeServerProvider);
        }
        await changed.future;
      } finally {
        for (final subscription in watches) {
          subscription.close();
        }
      }
      if (stopped) return false;
    }
    return isSameAccount;
  }

  /// Whether this account is still the one in charge, with no user known
  /// yet and a sign-in of it under way: not signed out, its session not
  /// ended, no other account or server address in charge.
  bool _signingIn() {
    final now = AccountScope.capture(_container);
    if (now._user != null || now.account != account) return false;
    final status = _read(() => _container.read(authStatusProvider));
    return status != AuthStatus.unauthenticated &&
        status != AuthStatus.credentialError &&
        status != AuthStatus.error;
  }

  /// Whether the account in charge now is the same account as the one the
  /// request began under, however often its session was renewed since.
  /// For work that belongs to the account rather than to one session of it
  /// (a server mirror of a change it already made); every commit point of
  /// a request still goes through [require]. Begun while no user was known,
  /// nothing but the same session proves it is the same account
  /// ([isCurrent]).
  bool get isSameAccount {
    if (_user == null) return isCurrent;
    return AccountScope.capture(_container).identity == identity;
  }

  /// Whether the account in charge is still the one the request began
  /// under, with nothing changed in between.
  bool get isCurrent => AccountScope.capture(_container).stay == stay;

  /// This stay of the account in charge, as a key: another one once it was
  /// away, or has another session.
  Object get stay => (
    primary,
    _session,
    preferenceAccount,
    _switches,
  );

  /// Refuses with `auth.sessionExpired`, `reason: account`, once another
  /// account is in charge than the one the request began under. [what]
  /// names the commit point in the log line.
  void require(String what) {
    if (isCurrent) return;
    throw RpcError(
      code: ConduitErrorCodes.sessionExpired,
      args: const <String, String>{'reason': 'account'},
      debugMessage: 'the account changed before $what',
    );
  }

  /// The server address, read only from a server state already kept: a
  /// capture never starts one (a container without the app's storage could
  /// not build it).
  static String? _serverAddress(ProviderContainer container) {
    if (!container.read(activeServerProvider.exists)) return null;
    final url = _read(() => container.read(activeServerProvider))?.value?.url;
    return url == null ? null : openWebUiServerIdentityUrl(url);
  }

  /// Read only from a state already kept, as [_serverAddress] is: nobody else
  /// switched it on.
  static int? _demoShown(ProviderContainer container) =>
      container.read(reviewerModeProvider.exists) && demoIsOn(container.read)
      ? container.read(demoRunProvider)
      : null;

  /// A sign the container cannot give (a test's container without it)
  /// counts as none, the same at capture and at every check.
  static T? _read<T>(T Function() read) {
    try {
      return read();
    } on Object {
      return null;
    }
  }
}

/// The id the chat [chatId] names goes by now, in the protocol's form
/// ([currentChatId]): a request that names a chat's `local:` id after it
/// moved to the server's, or an Open WebUI chat by an id scoped to its
/// store, has its id replaced as it comes in. Null when the id stays as it
/// is, so the request goes on with no wait and under the account it came
/// under. Otherwise the request is refused once another account is in
/// charge, as one that reached the core then would be.
///
/// An id scoped to an account's store (Open WebUI's or LibreChat's) names
/// that store's chat, and only the account in charge has its store open:
/// one scoped to the other is not found, rather than taken for the chat its
/// raw id names here. An Open WebUI one goes on in raw form; a LibreChat
/// one keeps its scope, which is how LibreChat's chats are dispatched.
Future<String>? movedChatId(ProviderContainer container, String chatId) {
  refuseOtherAccountsChat(container, chatId);
  final current = currentChatId(container, chatId);
  if (current == chatId) return null;
  final account = AccountScope.capture(container);
  return Future<String>.value(current).then((now) {
    account.require('the chat\'s id was read');
    return now;
  });
}

/// Refuses [chatId] when it is scoped to the store of an account that is
/// not in charge ([movedChatId]): synchronous, and starts nothing, so a
/// request naming several chats checks them all before it looks any up.
void refuseOtherAccountsChat(ProviderContainer container, String chatId) {
  final owner = ChatStorageIdentity.parse(chatId).storage;
  final inCharge =
      container.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
      ? ChatStorageKind.libreChat
      : ChatStorageKind.openWebUi;
  if ((owner == ChatStorageKind.openWebUi ||
          owner == ChatStorageKind.libreChat) &&
      owner != inCharge) {
    throw const RpcError(
      code: ConduitErrorCodes.notFound,
      debugMessage: 'no such chat for the account in charge',
    );
  }
}
