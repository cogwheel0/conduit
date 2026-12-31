import 'dart:async';

import 'package:riverpod/riverpod.dart';

import '../auth/openwebui_session_key.dart' show openWebUiSessionKey;
import '../features/auth/providers/unified_auth_providers.dart';
import '../utils/read_settled.dart' show HeldForAnotherAccount;
import 'app_providers.dart';
import 'backend_mode_providers.dart';
import 'primary_account_providers.dart' show libreChatActiveAccountIdProvider;

typedef _Known = ({
  String? server,
  String? user,
  String? session,
  String? libreChat,
});

/// The account in use, for what is held for one account only
/// ([HeldForAccount]): the same object for as long as it is the same account,
/// so that nothing is read again for what is only learned of it, or renewed.
final class ListAccount {
  ListAccount._();

  /// Whether it is known who it is, or once was: before that, only their
  /// session is.
  bool get isKnown => _isKnown;
  bool _isKnown = false;
}

final listAccountProvider = NotifierProvider<_AccountInUse, ListAccount>(
  _AccountInUse.new,
);

final class _AccountInUse extends Notifier<ListAccount> {
  _Known? _known;
  ListAccount _account = ListAccount._();

  @override
  ListAccount build() {
    final now = _now();
    final before = _known;
    if (before == null || !_isSame(before, now)) {
      _known = now;
      return _account = ListAccount._().._isKnown = _names(now);
    }
    _known = (
      server: now.server ?? before.server,
      user: now.user ?? before.user,
      session: now.session ?? before.session,
      libreChat: now.libreChat,
    );
    return _account.._isKnown = _names(_known!);
  }

  /// LibreChat's account names itself.
  static bool _names(_Known who) => who.user != null || who.libreChat != null;

  _Known _now() {
    final libreChat =
        ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? ref.watch(libreChatActiveAccountIdProvider)
        : null;
    final user = ref.watch(currentUserProvider2.select((user) => user?.id));
    // As an app starts or switches, the client has the next session before the
    // sign-in says whose it is.
    final clientSession = ref.watch(
      apiAuthTokenMirrorProvider.select(openWebUiSessionKey),
    );
    final session = ref.watch(openWebUiSessionKeyProvider) ?? clientSession;
    // Without an account, nothing asks for the saved servers.
    if (user == null && (session == null || session.isEmpty)) {
      return (server: null, user: null, session: null, libreChat: libreChat);
    }
    // The client's session names its account. The saved servers are read
    // apart from the sign-in, and still give the last one meanwhile.
    final client = ref.read(apiAuthTokenMirrorProvider.notifier);
    final saved = ref.watch(
      activeServerProvider.select(
        (value) => value.isLoading ? null : value.value?.id,
      ),
    );
    return (
      server: (clientSession == session ? client.account : null) ?? saved,
      user: user,
      session: session,
      libreChat: libreChat,
    );
  }

  /// The same user of the same server, also signed in anew or with a renewed
  /// token. While the user is not known, as when a sign-in is being checked, or
  /// the server, as when the app starts, the session tells.
  static bool _isSame(_Known before, _Known now) {
    if (before.libreChat != now.libreChat) return false;
    if (before.server == null ||
        now.server == null ||
        before.user == null ||
        now.user == null) {
      return before.session == now.session &&
          (before.server ?? now.server) == (now.server ?? before.server) &&
          (before.user ?? now.user) == (now.user ?? before.user);
    }
    return before.server == now.server && before.user == now.user;
  }
}

/// A notifier whose value belongs to one account, and is never there for the
/// next one.
///
/// Riverpod carries the last value into every rebuild, for as long as the new
/// one loads and also when it fails, and a failure until the next answer. That
/// is wanted for the same account: a refresh keeps what is shown.
/// [startForAccount] drops both for another one.
mixin HeldForAccount<T> on AnyNotifier<AsyncValue<T>, T> {
  ListAccount? _heldFor;

  /// What was held before it was known whose it is: often an empty list, as
  /// for somebody signed out.
  bool _heldForUnknown = false;

  /// The first line of `build`, before anything reads [state] or waits.
  void startForAccount() {
    final now = ref.watch(listAccountProvider);
    final before = _heldFor;
    _heldFor = now;
    final isTheirs =
        identical(before, now) && !(_heldForUnknown && now.isKnown);
    if (before != null && !isTheirs && (state.hasValue || state.hasError)) {
      state = emptyForAccount<T>();
    }
    _heldForUnknown = false;
    listenSelf((_, next) {
      if (next.hasValue && !next.isLoading && !next.hasError) {
        _heldForUnknown = !now.isKnown;
      }
    });
  }

  /// A check for an answer on its way: whether the account it is for, the one
  /// in use now, still is when it comes. To be asked where [state] is set.
  bool Function() stillHeldForNow() {
    final then = ref.read(listAccountProvider);
    return () => ref.mounted && identical(then, ref.read(listAccountProvider));
  }
}

/// Loading, with no value. Riverpod adds the last value to a state that is
/// only loading or only failed, and takes one that is both as it is. There is
/// no constructor for that: it comes of a failed read that begins again.
AsyncValue<T> emptyForAccount<T>() {
  var failed = false;
  final read = FutureProvider<T>((ref) {
    if (failed) return Completer<T>().future;
    failed = true;
    throw const HeldForAnotherAccount();
  }, retry: (_, _) => null);
  final container = ProviderContainer();
  try {
    container
      ..read(read)
      ..invalidate(read, asReload: true);
    return container.read(read);
  } finally {
    container.dispose();
  }
}
