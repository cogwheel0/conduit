import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/network/network_address.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:synchronized/synchronized.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show lastServerAnswerWhileRefreshed;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/providers/account_change_chats.dart'
    show AccountChange;
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/app_providers.dart' show demoIsOn;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Preference that turns the LibreChat backend off (or back on).
const String kLibreChatBackendEnabledPreference = 'librechat_backend_enabled_v1';

/// Whether LibreChat can be added and used. On, labelled Beta while it is
/// new; [kLibreChatBackendEnabledPreference] set to false turns it off.
final libreChatBackendEnabledProvider = Provider<bool>(
  (ref) => PreferencesStore.getBool(kLibreChatBackendEnabledPreference) ?? true,
);

/// The HTTP adapter LibreChat clients use; null for the platform's own.
/// Tests put a fake server here.
final libreChatHttpAdapterProvider = Provider<HttpClientAdapter?>(
  (ref) => null,
);

final libreChatRegistryStoreProvider = Provider<LibreChatRegistryStore>(
  (ref) => LibreChatRegistryStore(ref.watch(secureStorageProvider)),
);

/// The saved LibreChat accounts.
final libreChatRegistryProvider =
    AsyncNotifierProvider<LibreChatRegistryController, LibreChatRegistry>(
      LibreChatRegistryController.new,
    );

class LibreChatRegistryController extends AsyncNotifier<LibreChatRegistry> {
  LibreChatRegistryStore get _store => ref.read(libreChatRegistryStoreProvider);

  /// A full sign-out is clearing the accounts; see [blockForAppDataClear].
  bool _appDataClearBlocked = false;

  bool get isBlockedForAppDataClear => _appDataClearBlocked;

  @override
  Future<LibreChatRegistry> build() {
    final store = ref.watch(libreChatRegistryStoreProvider);
    if (_appDataClearBlocked) return Future.value(const LibreChatRegistry());
    if (PreferencesStore.getBool(PreferenceKeys.libreChatClearPending) ??
        false) {
      return _finishInterruptedClear(store);
    }
    return _read(store);
  }

  Future<LibreChatRegistry> _read(LibreChatRegistryStore store) async {
    final registry = await store.read();
    for (final account in registry.accounts) {
      unawaited(store.clearUnnamedSession(account));
    }
    return registry;
  }

  /// A full sign-out could not forget the accounts: none of what it left
  /// opens, and it is forgotten again now. Failing that, the next start
  /// tries again.
  Future<LibreChatRegistry> _finishInterruptedClear(
    LibreChatRegistryStore store,
  ) async {
    try {
      await store.deleteAll();
    } catch (error) {
      DebugLogger.warning(
        'clear-retry-failed',
        scope: 'librechat/registry',
        data: {'error': error.runtimeType.toString()},
      );
      // What is left must not come back through a new account's save,
      // which adds to the stored registry: no account changes until a later
      // start has cleared it.
      _appDataClearBlocked = true;
      return const LibreChatRegistry();
    }
    try {
      await PreferencesStore.putChecked(
        PreferenceKeys.libreChatClearPending,
        null,
      );
    } catch (error) {
      DebugLogger.warning(
        'clear-pending-unmark-failed',
        scope: 'librechat/registry',
        data: {'error': error.runtimeType.toString()},
      );
      // The next start clears the store again, so an account added now
      // would be lost then: none is, until a start gets this far.
      _appDataClearBlocked = true;
    }
    return const LibreChatRegistry();
  }

  Future<LibreChatRegistry> _update(
    LibreChatRegistry? Function(LibreChatRegistry current) change,
  ) async {
    if (_appDataClearBlocked) {
      throw StateError('LibreChat accounts are being cleared.');
    }
    final next = await _store.update(change);
    if (!_appDataClearBlocked) state = AsyncData(next);
    return next;
  }

  /// Before a full sign-out clears storage: no account is in use, so no
  /// session keeps serving requests or renews into the storage being
  /// cleared, and no change is saved, until [finishAppDataClear] or
  /// [resumeAfterAppDataClearAbort]. Waits for a change already saving.
  Future<void> blockForAppDataClear() async {
    _appDataClearBlocked = true;
    state = const AsyncData(LibreChatRegistry());
    await Future.wait<Object?>([_store.read(), _store.blockSessionWrites()]);
  }

  /// The clear did not happen: the accounts come back from storage.
  void resumeAfterAppDataClearAbort() {
    if (!_appDataClearBlocked) return;
    _appDataClearBlocked = false;
    _store.allowSessionWrites();
    ref.invalidateSelf();
  }

  /// The accounts were forgotten: new ones may be added again.
  void finishAppDataClear() => resumeAfterAppDataClearAbort();

  /// Saves [account], replacing the one with its id, and makes it the
  /// LibreChat account in use when [activate]. A server with accounts here
  /// keeps the Tailscale routing they have as this writes ([setRouting]
  /// changes it); only its first account brings one.
  Future<void> save(LibreChatAccount account, {bool activate = false}) =>
      _update((current) {
        final server = account.server;
        final routing =
            (current.savedServerAt(server.baseUrl) ?? server).tailscaleRouting;
        return current.upsert(
          account.copyWith(server: server.withRouting(routing)),
          activate: activate,
        );
      });

  /// Saves the account [accountId], saved at [from], as [change] makes it of
  /// what is saved as this writes: moved to another address, where its session
  /// is stored already ([LibreChatAccount.movedTo]). In use from then on when
  /// [activate]. All of it is one write, so the account is wholly at one
  /// address whenever that ends.
  ///
  /// A write can fail and have stored what it was given: what is stored then
  /// says whether the account moved. Throws when it did not.
  Future<void> move(
    String accountId, {
    required String from,
    required LibreChatAccount Function(LibreChatAccount saved) change,
    required bool activate,
  }) async {
    LibreChatAccount? moved;
    try {
      await _update((current) {
        final saved = current.byId(accountId);
        if (saved == null || saved.server.baseUrl != from) {
          throw StateError('The LibreChat account is not at that address.');
        }
        final next = change(saved);
        // As the accounts there reach that server, when it has some.
        moved = next.copyWith(
          server: current.savedServerAt(next.server.baseUrl),
        );
        return current.upsert(moved!, activate: activate);
      });
    } catch (_) {
      final stored = await _store.read();
      if (!_appDataClearBlocked) state = AsyncData(stored);
      if (moved == null || stored.byId(accountId) != moved) rethrow;
    }
  }

  /// Reaches the server at [baseUrl] by [routing] from now on, unless
  /// [mayWrite], asked just before this writes and given the accounts it
  /// changes, says no: then nothing is written.
  Future<void> setRouting(
    String baseUrl,
    ServerTailscaleRouting routing, {
    bool Function(LibreChatRegistry current)? mayWrite,
  }) => _update(
    (current) => (mayWrite?.call(current) ?? true)
        ? current.withRouting(baseUrl, routing)
        : null,
  );

  /// Makes [accountId] the LibreChat account in use. Taking up another
  /// account counts as using it: a sign-out of the account in charge hands
  /// the Chats tab to the one used last.
  Future<void> setActive(String? accountId) => _update((current) {
    final account = accountId == null || accountId == current.activeId
        ? null
        : current.byId(accountId);
    if (account == null) return current.withActive(accountId);
    return current.upsert(
      account.copyWith(lastUsedAt: DateTime.now().toUtc()),
      activate: true,
    );
  });

  Future<void> remove(String accountId) =>
      _update((current) => current.remove(accountId));

  /// Forgets the entry [unreadId] that could not be read
  /// ([LibreChatUnreadAccount.id]).
  Future<void> removeUnread(String unreadId) =>
      _update((current) => current.removeUnread(unreadId));

  /// Forgets every LibreChat account and session.
  Future<void> clear() async {
    await _store.deleteAll();
    state = const AsyncData(LibreChatRegistry());
  }
}

/// Records that a full sign-out could not forget the LibreChat accounts, so
/// the next start does before any opens. Written past the clear's write
/// barrier; best effort, as the sign-out has nothing left to undo.
Future<void> markLibreChatClearPending() async {
  try {
    await PreferencesStore.putChecked(
      PreferenceKeys.libreChatClearPending,
      true,
      bypassAppDataClearBarrier: true,
    );
  } catch (error) {
    DebugLogger.warning(
      'clear-pending-record-failed',
      scope: 'librechat/registry',
      data: {'error': error.runtimeType.toString()},
    );
  }
}

/// The LibreChat account in use, whether or not LibreChat is primary.
final activeLibreChatAccountProvider = Provider<LibreChatAccount?>(
  (ref) => ref.watch(libreChatRegistryProvider).asData?.value.active,
);

/// Where the active LibreChat account's session stands.
sealed class LibreChatSessionState {
  const LibreChatSessionState();
}

/// No LibreChat account is in use.
final class LibreChatNoAccount extends LibreChatSessionState {
  const LibreChatNoAccount();
}

/// [account] is signed in; requests go through [handle].
final class LibreChatSignedInState extends LibreChatSessionState {
  const LibreChatSignedInState(this.account, this.handle);

  final LibreChatAccount account;
  final LibreChatSessionHandle handle;
}

/// [account]'s session ended (expired, revoked, or never saved): it needs
/// signing in again. Its local history stays.
final class LibreChatNeedsSignIn extends LibreChatSessionState {
  const LibreChatNeedsSignIn(this.account);

  final LibreChatAccount account;
}

/// The session of the active LibreChat account.
final libreChatSessionProvider =
    AsyncNotifierProvider<LibreChatSessionController, LibreChatSessionState>(
      LibreChatSessionController.new,
    );

class LibreChatSessionController extends AsyncNotifier<LibreChatSessionState> {
  @override
  Future<LibreChatSessionState> build() async {
    // Read again only for another session: another account's, or that of one
    // that moved to another address. One saved with other settings (how its
    // server is reached, its name) keeps its session: loading it again would
    // tell everything that listens that nobody is signed in.
    ref.watch(
      activeLibreChatAccountProvider.select((account) => account?.sessionId),
    );
    var account = ref.read(activeLibreChatAccountProvider);
    final sessionId = account?.sessionId;
    ref.listen(activeLibreChatAccountProvider, (_, next) {
      if (next == null || next.sessionId != sessionId) return;
      account = next;
      switch (state) {
        case AsyncData(value: LibreChatSignedInState(:final handle)):
          state = AsyncData(LibreChatSignedInState(next, handle));
        case AsyncData(value: LibreChatNeedsSignIn()):
          state = AsyncData(LibreChatNeedsSignIn(next));
        case _:
      }
    });
    return _open(account, () => account!);
  }

  /// The session of [account], whose settings as saved now [current] gives.
  Future<LibreChatSessionState> _open(
    LibreChatAccount? account,
    LibreChatAccount Function() current,
  ) async {
    if (account == null) {
      // A registry still loading has not said there is no account. Read as
      // none, a slow start would send a returning user to set up or sign
      // in before their saved session had loaded.
      final registry = await ref.watch(libreChatRegistryProvider.future);
      if (registry.active == null) return const LibreChatNoAccount();
      // The account it names reaches the watch above, which builds this
      // again with it; until then the session stays loading.
      return Completer<LibreChatSessionState>().future;
    }
    final store = ref.read(libreChatRegistryStoreProvider).sessionStore(
      account.sessionId,
    );
    final saved = await store.read();
    if (saved == null) return LibreChatNeedsSignIn(current());
    if (saved.user.id != account.userId) {
      // A session that belongs to someone else never opens this account.
      DebugLogger.warning('session-user-mismatch', scope: 'librechat/session');
      await store.clear();
      return LibreChatNeedsSignIn(current());
    }
    final adapter = ref.read(libreChatHttpAdapterProvider);
    LibreChatAuthService? renewing;
    final handle = LibreChatSessionHandle(
      session: saved,
      store: store,
      renew: (session) async {
        final auth = renewing = LibreChatAuthService(
          current().server,
          adapter: adapter,
        );
        try {
          return await auth.renew(session);
        } finally {
          auth.close();
        }
      },
    );
    final ended = handle.changes.where((session) => session == null).listen((
      _,
    ) {
      if (ref.mounted) state = AsyncData(LibreChatNeedsSignIn(current()));
    });
    ref.onDispose(() {
      unawaited(ended.cancel());
      unawaited(handle.dispose());
      renewing?.close();
    });
    return LibreChatSignedInState(current(), handle);
  }
}

/// The signed-in session handle, or null when LibreChat is not signed in.
final libreChatSessionHandleProvider = Provider<LibreChatSessionHandle?>((
  ref,
) {
  final state = ref.watch(libreChatSessionProvider).asData?.value;
  return state is LibreChatSignedInState ? state.handle : null;
});

/// The HTTP client of the signed-in LibreChat account. None in the demo, which
/// reaches no backend.
final libreChatHttpClientProvider = Provider<LibreChatHttpClient?>((ref) {
  if (demoIsOn(ref.watch)) return null;
  final state = ref.watch(libreChatSessionProvider).asData?.value;
  if (state is! LibreChatSignedInState) return null;
  final client = LibreChatHttpClient(
    server: state.account.server,
    session: state.handle,
    adapter: ref.watch(libreChatHttpAdapterProvider),
  );
  ref.onDispose(client.close);
  return client;
});

final libreChatApiServiceProvider = Provider<LibreChatApiService?>((ref) {
  final client = ref.watch(libreChatHttpClientProvider);
  return client == null ? null : LibreChatApiService(client);
});

final libreChatStreamClientProvider = Provider<LibreChatStreamClient?>((ref) {
  final client = ref.watch(libreChatHttpClientProvider);
  return client == null ? null : LibreChatStreamClient(client);
});

/// What the signed-in user may do on their LibreChat server.
final libreChatCapabilitiesProvider = FutureProvider<LibreChatCapabilities>((
  ref,
) async {
  final api = ref.watch(libreChatApiServiceProvider);
  final state = ref.watch(libreChatSessionProvider).asData?.value;
  if (api == null || state is! LibreChatSignedInState) {
    return LibreChatCapabilities.minimal;
  }
  final sessionRole = state.handle.current?.user.role;
  final role = sessionRole ?? state.account.role ?? 'USER';
  // A renewal can bring another role, and with it other permissions.
  final roleChanges = state.handle.changes
      .where((session) => session != null && session.user.role != sessionRole)
      .listen((_) => ref.invalidateSelf());
  ref.onDispose(roleChanges.cancel);
  // A role that cannot be read fails the lot, to be asked again, rather than
  // reading as one that grants everything.
  final results = await Future.wait<Object?>([
    api.startupConfig(),
    api.rolePermissions(role),
    api.endpoints(),
    api.searchEnabled().catchError((Object _) => false),
  ]);
  return LibreChatCapabilities.from(
    startupConfig: results[0]! as Map<String, dynamic>,
    permissions: results[1]! as Map<String, dynamic>,
    endpoints: results[2]! as Map<String, dynamic>,
    serverSearch: results[3]! as bool,
  );
});

/// Whether the LibreChat account may make links to its chats, as far as its
/// server said: until it has, nothing is off, and what it said last holds while
/// it can't be asked again. The press asks for what isn't known.
final libreChatSharingOfferedProvider =
    NotifierProvider<LibreChatSharingOffered, bool>(
      LibreChatSharingOffered.new,
    );

class LibreChatSharingOffered extends Notifier<bool> {
  /// What each account's server said last.
  final _said = <String?, bool>{};

  @override
  bool build() {
    final accountId = ref.watch(
      activeLibreChatAccountProvider.select((account) => account?.id),
    );
    // Without a session the rights read as none, which no server said.
    final session = ref.watch(libreChatSessionProvider).asData?.value;
    final now = session is LibreChatSignedInState
        ? lastServerAnswerWhileRefreshed(
            ref.watch(libreChatCapabilitiesProvider),
          )?.sharedLinks
        : null;
    if (now != null) _said[accountId] = now;
    return _said[accountId] ?? true;
  }
}

/// The file a LibreChat account's local database lives in:
/// `librechat_<base64url of the account id>`, apart from the `server_*`
/// files Open WebUI accounts use, so neither side's sweeps touch the other.
String libreChatDatabaseFileName(String accountId) =>
    'librechat_${base64Url.encode(utf8.encode(accountId)).replaceAll('=', '')}';

/// A [libreChatDatabaseFileName] file or one of its SQLite siblings.
final RegExp _libreChatDatabaseFile = RegExp(
  r'^(librechat_[A-Za-z0-9_-]+)\.sqlite(-journal|-wal|-shm)?$',
);

/// The LibreChat database files a sign-out could not delete, which stay
/// closed until they are; see [DatabaseManager.recordPendingWipe].
const String kLibreChatPendingDatabaseWipePreference =
    PreferenceKeys.libreChatPendingDatabaseWipe;

/// Owns the LibreChat account databases. Separate from Open WebUI's manager,
/// which keeps one database open at a time and would close a LibreChat one
/// whenever an Open WebUI provider opened its own.
final libreChatDatabaseManagerProvider = Provider<DatabaseManager>((ref) {
  final manager = DatabaseManager(
    opener: () => ref.read(databaseOpenerProvider),
    databaseFileName: libreChatDatabaseFileName,
    databaseFilePattern: _libreChatDatabaseFile,
    pendingWipeKey: kLibreChatPendingDatabaseWipePreference,
  );
  // Every LibreChat database opens through this manager, so starting here
  // finishes deleting what an earlier sign-out left before any of them can.
  if (PreferencesStore.containsKey(kLibreChatPendingDatabaseWipePreference)) {
    manager.resumePendingWipe();
    unawaited(
      manager.finishPendingWipe().catchError((Object error) {
        // The record stays, so the next start tries again.
        DebugLogger.warning(
          'pending-wipe-failed',
          scope: 'librechat/accounts',
          data: {'error': error.runtimeType.toString()},
        );
      }),
    );
  }
  // On dispose nobody can wait for the close: a failed one is logged, not
  // left to escape.
  ref.onDispose(
    () => unawaited(
      manager.closeActive().catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'close-active-failed',
          scope: 'librechat/accounts',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    ),
  );
  return manager;
});

/// The signed-in LibreChat account's local database, or null.
///
/// An account id is derived from its user and the server's address at the first
/// sign-in, so an account's file can only ever hold that user's chats; the session's user was checked
/// against the account before it was signed in.
///
/// Switching A -> B -> A quickly can ask for A while its first connection is
/// still closing; it is null until that has finished, then opens.
final libreChatDatabaseProvider = Provider<AppDatabase?>((ref) {
  final state = ref.watch(libreChatSessionProvider).asData?.value;
  if (state is! LibreChatSignedInState) return null;
  final manager = ref.watch(libreChatDatabaseManagerProvider);
  switch (manager.openForServerIdIfReady(state.account.id)) {
    case DatabaseOpenReady(:final database):
      return database;
    case DatabaseOpenDeferred(:final retryAfter):
      void retry() {
        if (ref.mounted) ref.invalidateSelf();
      }
      unawaited(
        retryAfter.then<void>(
          (_) => retry(),
          onError: (Object _, StackTrace _) => retry(),
        ),
      );
      return null;
  }
});

/// Adds, signs out of and forgets LibreChat accounts.
final libreChatAccountsProvider = Provider<LibreChatAccounts>(
  LibreChatAccounts.new,
);

final class LibreChatAccounts {
  LibreChatAccounts(this._ref);

  final Ref _ref;

  /// A sign-in's save and a sign-out run one at a time, so a sign-in that
  /// lands while a sign-out forgets the account is either before it (and goes
  /// with it) or after it (and saves the account anew) -- never undone
  /// halfway.
  final Lock _accountChanges = Lock();

  LibreChatRegistryStore get _store => _ref.read(libreChatRegistryStoreProvider);

  /// Saves the account [session] signed in to on [server] with its session,
  /// and makes it the LibreChat account in use when [activate]. Sign-in
  /// screens save without activating and switch through
  /// `PrimaryAccountSwitcher`, which asks before stopping a reply.
  ///
  /// [routing] is how the server is to be reached when that was picked for
  /// this sign-in, Automatic too: an account that moves to [server] goes by
  /// it, else it keeps how it is reached.
  ///
  /// [stillCurrent], from a sign-in step, is asked after every wait and
  /// last just before the session, or an account's new address, is written:
  /// once it answers false the step was superseded, nothing is saved and
  /// [AccountChangeSuperseded] is thrown.
  Future<LibreChatAccount> saveSignedIn({
    required LibreChatServer server,
    required LibreChatSession session,
    ServerTailscaleRouting? routing,
    LibreChatServerInfo? info,
    bool activate = true,
    bool Function()? stillCurrent,
  }) async {
    void requireCurrent() {
      if (stillCurrent != null && !stillCurrent()) {
        throw const AccountChangeSuperseded();
      }
    }

    requireCurrent();
    final registryController = _ref.read(libreChatRegistryProvider.notifier);
    if (registryController.isBlockedForAppDataClear) {
      throw StateError('LibreChat accounts are being cleared.');
    }
    final store = _store;
    final clears = store.clears;
    final registry = await _ref.read(libreChatRegistryProvider.future);
    requireCurrent();
    final userId = session.user.id;
    final mover = registry.of(userId, server.baseUrl) == null
        ? await _movingTo(server, userId, registry)
        : null;
    requireCurrent();
    late LibreChatAccount account;
    await _accountChanges.synchronized(() async {
      // Asked after each wait. Every account can have been signed out of
      // meanwhile: the sign-in is from before that, and is not saved into the
      // storage cleared since.
      void requireWanted() {
        if (store.clears != clears) {
          throw StateError('LibreChat accounts were cleared meanwhile.');
        }
        requireCurrent();
      }

      requireWanted();
      // As they are now: another sign-in can have saved an account at that
      // address, or moved this one there, while the server was asked.
      final saved = await _ref.read(libreChatRegistryProvider.future);
      final there = saved.of(userId, server.baseUrl);
      LibreChatAccount signedIn(LibreChatAccount account) =>
          account.withUser(session.user).copyWith(
            serverTitle: info?.appTitle,
            lastUsedAt: DateTime.now().toUtc(),
          );
      final from = there == null && mover != null ? saved.byId(mover.id) : null;
      if (from != null && from.server.baseUrl == mover!.server.baseUrl) {
        account = from;
        await _move(
          from,
          session,
          change: (saved) {
            requireWanted();
            final moved = signedIn(saved.movedTo(server.baseUrl));
            return routing == null
                ? moved
                : moved.copyWith(server: moved.server.withRouting(routing));
          },
          requireWanted: requireWanted,
          activate: activate,
        );
        return;
      }
      account = signedIn(
        there?.copyWith(server: server) ??
            LibreChatAccount.forUser(
              server,
              session.user,
              id: saved.newIdFor(userId, server.baseUrl),
            ),
      );
      // A session this replaces may still be saving a renewal or a cookie:
      // what it is writing lands first, and nothing it writes later
      // overwrites this one.
      await store.retireSessionStores(account.sessionId);
      try {
        // That can wait on a session still ending, across a full sign-out.
        requireWanted();
        await store.sessionStore(account.sessionId).write(session);
        await _ref
            .read(libreChatRegistryProvider.notifier)
            .save(account, activate: activate);
      } catch (_) {
        // The session in use was cut off from its store above: it reloads,
        // onto one it can write to again.
        _ref.invalidate(libreChatSessionProvider);
        rethrow;
      }
    });
    // Read for the account in use before another takes over. While nothing
    // listens the session held stays as it was: this account, signed out of and
    // in again, would have the ended one's.
    _ref.read(libreChatSessionProvider);
    // A session saved again for the account in use must reload -- in use
    // now: one switched to while this waited has read no session yet.
    final activeNow = _ref.read(libreChatRegistryProvider).value?.activeId;
    if (activate || activeNow == account.id) {
      _ref.invalidate(libreChatSessionProvider);
    }
    return _ref.read(libreChatRegistryProvider).value?.byId(account.id) ??
        account;
  }

  /// Moves [from] to the address [session] was given at, as [change] makes it
  /// of what is saved then. The session is stored first, by a name nobody
  /// reads; the one write that changes the address names it. Until then the
  /// session before stays in use and saves its renewals; after it, nothing
  /// reads that one, and it is deleted.
  Future<void> _move(
    LibreChatAccount from,
    LibreChatSession session, {
    required LibreChatAccount Function(LibreChatAccount saved) change,
    required void Function() requireWanted,
    required bool activate,
  }) async {
    final store = _store;
    final next = from.otherSessionId;
    // One left there by an earlier try may still be being deleted.
    await store.retireSessionStores(next);
    requireWanted();
    final sessions = store.sessionStore(next);
    try {
      await sessions.write(session);
      await _ref
          .read(libreChatRegistryProvider.notifier)
          .move(
            from.id,
            from: from.server.baseUrl,
            change: change,
            activate: activate,
          );
    } catch (_) {
      await _clearUnnamed(sessions, next, of: from.id);
      rethrow;
    }
    await store.retireSessionStores(from.sessionId);
    await _clearUnnamed(
      store.sessionStore(from.sessionId),
      from.sessionId,
      of: from.id,
    );
  }

  /// Deletes the session [sessionId], in [sessions], unless the account [of]
  /// is saved with it. Best effort: one left behind is read by nobody, and goes
  /// at the next start.
  Future<void> _clearUnnamed(
    LibreChatSessionStore sessions,
    String sessionId, {
    required String of,
  }) async {
    try {
      final saved = (await _store.read()).byId(of);
      if (saved?.sessionId != sessionId) await sessions.clear();
    } catch (error) {
      DebugLogger.warning(
        'unnamed-session-clear-failed',
        scope: 'librechat/accounts',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }

  /// The account of [userId], who just signed in at [server], that is saved at
  /// an http address of the same host which sends a sign-in on to [server] now.
  /// Saved with [server], it moves there with its id, and so with its chats,
  /// drafts and what waits. Null when there is none: then the sign-in is a new
  /// account's.
  Future<LibreChatAccount?> _movingTo(
    LibreChatServer server,
    String userId,
    LibreChatRegistry registry,
  ) async {
    final to = Uri.parse(server.baseUrl);
    if (!to.isScheme('https')) return null;
    for (final account in registry.accounts) {
      final from = Uri.parse(account.server.baseUrl);
      if (account.userId != userId ||
          !from.isScheme('http') ||
          !sameNetworkHost(from.host, to.host)) {
        continue;
      }
      final asking = LibreChatAuthService(
        account.server,
        adapter: _ref.read(libreChatHttpAdapterProvider),
      );
      try {
        if (await asking.httpsOfSignIn() == server.baseUrl) return account;
      } finally {
        asking.close();
      }
    }
    return null;
  }

  void _scopeEnded(String scope) {
    try {
      _ref.read(hostNotificationScopeEndedProvider)(scope);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'host-scope-ended-hook-failed',
        scope: 'librechat/accounts',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Signs [accountId] out: forgets it with its local database, and has its
  /// server end the session once that is off this device (best effort). The
  /// answer is not waited for: the account is gone here whatever it is.
  Future<void> signOut(String accountId) async {
    if (_ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat &&
        _ref.read(activeLibreChatAccountProvider)?.id == accountId) {
      _ref.read(endAccountCallsProvider)(
        AccountChange.chatsAccount,
        deletes: true,
      );
    }
    await _accountChanges.synchronized(() => _forget(accountId));
  }

  /// [signOut]'s work, inside [_accountChanges]. Each step is tried, whatever
  /// became of the one before, and the first failure is thrown after the last.
  /// The account stays saved while a session of it does: one can sign out again.
  Future<void> _forget(String accountId) async {
    Object? firstError;
    StackTrace? firstStackTrace;
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    final registry = await _ref.read(libreChatRegistryProvider.future);
    final account = registry.byId(accountId);
    var session = account == null
        ? null
        // Unread, it only can't be ended on its server.
        : await _store
              .sessionStore(account.sessionId)
              .read()
              .then<LibreChatSession?>((kept) => kept, onError: (_, _) => null);
    // The session in use ends first: a renewal or cookie it is still
    // saving lands before the clear, and none it makes later reaches the
    // store. It can be newer than what is stored.
    final live = _ref.read(libreChatSessionProvider).asData?.value;
    if (live is LibreChatSignedInState && live.account.id == accountId) {
      session = live.handle.current ?? session;
      // Ended here even where the store refuses: it is asked again below.
      await live.handle.end().onError((_, _) {});
    }
    // So does one switched away from, which can still be saving: what it
    // is writing lands first, and nothing it writes later is kept.
    for (final sessionId in LibreChatAccount.sessionIdsOf(accountId)) {
      await attempt(() async {
        await _store.retireSessionStores(sessionId);
        // Through a store handed out now: the one read above is retired.
        await _store.sessionStore(sessionId).clear();
      });
    }
    // Asked also when the session or the account can't be removed: a later
    // try may not know the session any more.
    if (account != null && session != null) _endOnServer(account, session);
    if (firstError == null) {
      await attempt(
        () => _ref.read(libreChatRegistryProvider.notifier).remove(accountId),
      );
    }
    // Its replies' notifications name its chats: they go with it.
    _scopeEnded(NotificationScope.libreChat(accountId).value);
    try {
      await _ref.read(libreChatDatabaseManagerProvider).deleteFor(accountId);
    } catch (error) {
      DebugLogger.warning(
        'database-delete-failed',
        scope: 'librechat/accounts',
        data: {'error': error.runtimeType.toString()},
      );
      await _holdLeftoverDatabases(
        keepSavedAccounts: true,
        fallback: {libreChatDatabaseFileName(accountId)},
      );
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  /// Removes the saved entry [unreadId] that could not be read, and what this
  /// device keeps for the account it was. Its server is not told: the entry
  /// does not say how to reach it. The entry goes first, so its server is no
  /// longer held whatever follows.
  Future<void> removeUnread(String unreadId) =>
      _accountChanges.synchronized(() async {
        // As it is now: a sign-in to that account, saved while this waited,
        // has taken the entry's place, and stays.
        final registry = await _ref.read(libreChatRegistryProvider.future);
        final entry = registry.unread
            .where((entry) => entry.id == unreadId)
            .firstOrNull;
        if (entry == null) return;
        await _ref
            .read(libreChatRegistryProvider.notifier)
            .removeUnread(unreadId);
        final accountId = entry.accountId;
        if (accountId == null || registry.byId(accountId) != null) return;
        if (registry.unread.any(
          (other) => other.id != unreadId && other.accountId == accountId,
        )) {
          return;
        }
        await _forget(accountId);
      });

  /// Has [account]'s server end [session], without waiting for it.
  void _endOnServer(LibreChatAccount account, LibreChatSession session) {
    final auth = LibreChatAuthService(
      account.server,
      adapter: _ref.read(libreChatHttpAdapterProvider),
    );
    unawaited(auth.signOut(session).whenComplete(auth.close));
  }

  /// Keeps the databases on disk that no saved account owns closed until
  /// they are deleted, in this run or the next: a sign-out that could not
  /// delete one would otherwise leave it with nothing to retry, and open it
  /// again for the same account. With [keepSavedAccounts], the databases of
  /// accounts still saved are left alone. [fallback] when the files cannot be
  /// listed; null for every LibreChat database.
  Future<void> _holdLeftoverDatabases({
    required bool keepSavedAccounts,
    required Set<String>? fallback,
  }) async {
    final manager = _ref.read(libreChatDatabaseManagerProvider);
    Set<String>? leftover = fallback;
    try {
      final registry = keepSavedAccounts
          ? await _store.read()
          : const LibreChatRegistry();
      final kept = {
        for (final account in registry.accounts)
          libreChatDatabaseFileName(account.id),
        for (final entry in registry.unread)
          if (entry.accountId case final id?) libreChatDatabaseFileName(id),
      };
      // One that names no id leaves unknown which database is its own: then
      // only the one asked about goes.
      if (registry.unread.every((entry) => entry.accountId != null)) {
        leftover = (await manager.serverDatabaseFileNames()).difference(kept);
      }
    } catch (_) {}
    if (leftover != null && leftover.isEmpty) return;
    try {
      // Added to, not replacing, what an earlier sign-out left pending.
      await manager.addPendingWipe(leftover);
    } catch (error) {
      // Held for this run all the same; only the next start cannot know.
      DebugLogger.warning(
        'pending-wipe-record-failed',
        scope: 'librechat/accounts',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }

  /// Every saved account with its session, read before a full sign-out
  /// clears the storage they live in.
  ///
  /// Best effort, as the server sign-outs it feeds are: an account or
  /// session that cannot be read is left out (or given no session), and the
  /// local clear goes ahead regardless.
  Future<List<(LibreChatAccount, LibreChatSession?)>> sessionsForSignOut()
  async {
    final LibreChatRegistry registry;
    try {
      registry = await _ref.read(libreChatRegistryProvider.future);
    } catch (error) {
      DebugLogger.warning(
        'sign-out-registry-unreadable',
        scope: 'librechat/accounts',
        data: {'error': error.runtimeType.toString()},
      );
      return const [];
    }
    final sessions = <(LibreChatAccount, LibreChatSession?)>[];
    for (final account in registry.accounts) {
      LibreChatSession? session;
      try {
        session = await _store.sessionStore(account.sessionId).read();
      } catch (error) {
        DebugLogger.warning(
          'sign-out-session-unreadable',
          scope: 'librechat/accounts',
          data: {'error': error.runtimeType.toString()},
        );
      }
      sessions.add((account, session));
    }
    return sessions;
  }

  /// After a full sign-out cleared local data: deletes every LibreChat
  /// database, [accounts]' and any no saved account names any more, and
  /// forgets the registry, then ends [accounts]' sessions on their servers
  /// without waiting. Databases that cannot be deleted stay closed until
  /// they are, in this run or the next.
  Future<void> forgetAfterSignOut(
    List<(LibreChatAccount, LibreChatSession?)> accounts,
  ) async {
    final manager = _ref.read(libreChatDatabaseManagerProvider);
    var databasesDeleted = true;
    try {
      await manager.deleteAllServerDatabases();
      await manager.finishPendingWipe();
    } catch (error) {
      databasesDeleted = false;
      DebugLogger.warning(
        'database-delete-failed',
        scope: 'librechat/accounts',
        data: {'error': error.runtimeType.toString()},
      );
    }
    try {
      await _ref.read(libreChatRegistryProvider.notifier).clear();
    } finally {
      // The servers are told whatever the local clear did: the retry a
      // failed clear leaves for the next start only forgets what is stored
      // here, and could not end these sessions.
      for (final (account, session) in accounts) {
        if (session != null) _endOnServer(account, session);
      }
      if (!databasesDeleted) {
        await _holdLeftoverDatabases(keepSavedAccounts: false, fallback: null);
      }
    }
  }

  /// Signs out of every LibreChat account, for "sign out of all".
  Future<void> signOutAll() async {
    final registry = await _ref.read(libreChatRegistryProvider.future);
    for (final account in registry.accounts) {
      try {
        await signOut(account.id);
      } on LibreChatApiException {
        // Each account's local state goes regardless; keep going.
      }
    }
    await _ref.read(libreChatRegistryProvider.notifier).clear();
  }
}
