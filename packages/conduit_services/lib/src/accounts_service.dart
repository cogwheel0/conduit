import 'dart:async';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart'
    show OpenWebUiWebSignInException;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/providers/kept_only_here.dart'
    show keptOnlyHereProvider;
import 'package:conduit_core/providers/account_change_chats.dart'
    show AccountChange;
import 'package:conduit_core/providers/account_change_reset.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show openWebUiSessionKeyProvider;
import 'package:conduit_core/models/openwebui_registry.dart'
    show OpenWebUiRegistry, isCapturedSessionHeader;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_names.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart' as backend;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/user_display_name.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'account_scope.dart';
import 'package:conduit_core/providers/demo_mode.dart';
import 'event_bus.dart';
import 'servers_service.dart';
import 'settled.dart';
import 'turns_service.dart';
import 'waiting_messages.dart';

/// An account in charge of the chats, or none, in one sign-in. [session] is
/// Open WebUI's ([openWebUiSessionKeyProvider]): LibreChat's accounts are each
/// one person's. Null where it, or [hasSession], can't be told now.
typedef _InCharge = ({
  PrimaryAccount primary,
  String? id,
  bool? hasSession,
  String? session,
});

/// Implements `accounts.*` over the core's [OpenWebUiAccountsController], the
/// layer mobile's Accounts page calls.
///
/// The controller decides everything that makes an account change safe:
/// which account takes over when the active one is signed out of (the most
/// recently used, preferring one still signed in), falling back to Direct or
/// Hermes when none is left, parking the session being left, purging a
/// removed account's local data, and folding a sign-in into the account the
/// same user already has on that server. This adds the boundary -- no token
/// leaves, errors leave as codes -- and the daemon's own running answers to
/// the controller's question "is a reply still being written".
final class AccountsService {
  AccountsService(
    this._container, {
    required EventBus events,
    this.turns,
    this.waiting,
    this.sharesAppContainer = false,
  }) : _events = events {
    _watches = <ProviderSubscription<Object?>>[
      // Which account is active, after a switch, an addition or a sign-in
      // through any window or path; and who has it.
      for (final owner in <ProviderListenable<Object?>>[
        settledActiveAccountIdProvider,
        activeAccountHolderProvider,
      ])
        _container.listen<Object?>(owner, (previous, next) {
          if (previous != null && previous != next && !sharesAppContainer) {
            _resetUserScoped();
          }
          _announceSoon();
        }),
      // What a server is called depends on the others saved: one renamed or
      // moved can change the name of another. While the accounts are read
      // again their last names stand, so a change over that read is seen.
      _container.listen<String?>(
        openWebUiAccountsProvider.select(
          (accounts) => accounts.value
              ?.map((entry) => '${entry.id}:${entry.serverName}')
              .join('|'),
        ),
        (previous, next) {
          if (previous != null && next != null) _announceSoon();
        },
      ),
      // A sign-in finishing, or a session ending, changes whether an account
      // has a session; finishing one also ends the addition it was for.
      _container.listen<bool>(
        authStateManagerProvider.select(
          (state) => state.asData?.value.isAuthenticated ?? false,
        ),
        (previous, next) {
          if (next) {
            noWayBackToDemo(_container);
            _endFinishedAddition();
            unawaited(_endLibreChatAddition());
          }
          _container.invalidate(openWebUiAccountsProvider);
          _announceSoon();
        },
      ),
      // Another sign-in to the same account.
      _container.listen<String?>(
        openWebUiSessionKeyProvider,
        (_, _) => _announceSoon(),
      ),
      // The LibreChat account in charge changing (to another LibreChat
      // account, to Open WebUI, or signed out) ends what it owned: the
      // composer's context, as mobile's startup listener does. The lists,
      // models and settings follow on their own, since they watch who owns
      // the chats.
      _container.listen<PrimaryAccountRef>(primaryAccountProvider, (
        previous,
        next,
      ) {
        if (previous != null &&
            previous.kind == backend.PrimaryAccountKind.libreChat &&
            previous.id != null &&
            previous != next) {
          _container.read(contextAttachmentsProvider.notifier).clearEverywhere();
        }
        _announceSoon();
      }),
      // Where a change ended: on its way it names nobody new.
      _container.listen<bool>(accountChangeUnderWayProvider, (_, underWay) {
        if (underWay) return;
        _nameChange();
        _changeOver?.complete();
        _changeOver = null;
        _announceSoon();
      }),
      // LibreChat accounts saved, removed, signed in or out.
      _container.listen<Object?>(
        libreChatRegistryProvider,
        (_, _) => _announceSoon(),
      ),
      _container.listen<Object?>(
        libreChatSessionProvider,
        (_, _) => _announceSoon(),
      ),
    ];
  }

  final ProviderContainer _container;
  final EventBus _events;

  /// The daemon's running answers, which the controller cannot see: they
  /// stream in chat scopes, not in the root's one open chat.
  final TurnsService? turns;

  /// None where the app's own chat is the one that is left: the core keeps
  /// what waits there.
  final WaitingMessages? waiting;

  late final List<ProviderSubscription<Object?>> _watches;

  /// The Open WebUI account being added while a LibreChat account owns the
  /// chats, and that LibreChat account, which Cancel goes back to. The core's
  /// own addition tracking is Open WebUI's (it parks no LibreChat account).
  /// Open while [_addingFromLibreChat].
  _LibreChatAddition? _libreChatAddition;
  bool _announceScheduled = false;
  String? _lastAnnounced;

  static const Uuid _uuid = Uuid();

  /// Who was in charge when last asked, and what windows know it under
  /// ([AccountList.inCharge]).
  _InCharge? _owner;

  String _inCharge = '';

  /// Done once the change under way is, for a list that waits for it.
  Completer<void>? _changeOver;

  /// Whether the services share an app's container. Its own listeners then
  /// reset the departing account's state, in the order the app needs,
  /// however the switch started: a second reset here would drop what they
  /// set for the next account.
  final bool sharesAppContainer;

  OpenWebUiAccountsController get _controller =>
      _container.read(openWebUiAccountsControllerProvider);

  void dispose() {
    _disposed = true;
    for (final watch in _watches) {
      watch.close();
    }
  }

  /// Set by [dispose]: an announcement already on its way says nothing.
  bool _disposed = false;

  /// What the departing account owned goes when the active account changes,
  /// through the reset the phone uses too.
  void _resetUserScoped() {
    try {
      resetOpenWebUiAccountState(_container);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'account-change-reset-failed',
        scope: 'daemon/accounts',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// What tells that another account, or sign-in, took the chats, read without
  /// a wait.
  Object _movesWithOwner() => (
    _container.read(accountChangeUnderWayProvider),
    _primary(),
    _container.read(settledActiveAccountIdProvider),
    _container.read(activeLibreChatAccountProvider)?.id,
    _container.read(openWebUiSessionKeyProvider),
    _libreChatSession(),
  );

  Future<AccountList> list() async {
    final owner = _movesWithOwner();
    final storage = _container.read(optimizedStorageServiceProvider);
    final results = await Future.wait<Object?>(<Future<Object?>>[
      readSettled(_container, openWebUiAccountsProvider.future),
      storage.getServerConfigsStrict(),
      _libreChatAccounts(),
    ]);
    final entries = results[0]! as List<OpenWebUiAccountEntry>;
    final configs = results[1]! as List<ServerConfig>;
    final libreChat = results[2]! as _LibreChatAccounts;
    final configsById = <String, ServerConfig>{
      for (final config in configs) config.id: config,
    };
    // The active account's user is loaded: fresher than its summary.
    final auth = _container.read(authStateManagerProvider).asData?.value;
    final activeUser = auth != null && auth.isAuthenticated ? auth.user : null;
    final adding = await _addingFromLibreChat();
    String? activeId;
    final accounts = <AccountSummary>[];
    for (final entry in entries) {
      if (entry.isActive) activeId = entry.id;
      final config = configsById[entry.id];
      final endpoint = entry.server.endpoints.first;
      final connection = config == null
          ? ServerSummary(
              id: entry.id,
              name: entry.serverName,
              url: endpoint.url,
              isActive: entry.isActive,
              hasStoredSession: entry.hasSession,
            )
          : ServersService.summarize(
              config,
              activeId: entry.isActive ? entry.id : '',
              hasStoredSession: entry.hasSession,
            ).copyWith(name: entry.serverName);
      final summary = entry.summary;
      final user = entry.isActive && activeUser != null
          ? AccountUser(
              name: (activeUser.name?.trim().isNotEmpty ?? false)
                  ? activeUser.name!.trim()
                  : activeUser.username,
              email: activeUser.email.isEmpty ? null : activeUser.email,
              greetingName: _greets(
                deriveUserDisplayName(activeUser, fallback: ''),
              ),
              avatarUrl: activeUser.profileImage,
            )
          : (summary.name == null &&
                summary.email == null &&
                summary.profileImage == null)
          ? null
          : AccountUser(
              name: summary.name,
              email: summary.email,
              greetingName: _greets(
                deriveUserDisplayName({
                  'name': summary.name,
                  'email': summary.email,
                }, fallback: ''),
              ),
              avatarUrl: summary.profileImage,
            );
      accounts.add(
        AccountSummary(
          id: entry.id,
          serverId: entry.server.id,
          connection: connection,
          user: user,
          isActive: entry.isActive,
          hasSession: entry.hasSession,
          lastUsedMs: summary.lastUsedAt?.millisecondsSinceEpoch,
        ),
      );
    }
    // What was read is of before a switch, or of both sides of it: named, it
    // would be another change of who is in charge, and the next list one more.
    if (_movesWithOwner() != owner) return list();
    final primary = _primary();
    // Another has the chats, but the change can still be undone: who it is,
    // and what windows know it under, are told once it is over.
    if (_container.read(accountChangeUnderWayProvider)) {
      final before = _owner;
      final id = primary == PrimaryAccount.openWebUi
          ? activeId
          : libreChat.activeId;
      if (before != null &&
          id != null &&
          (primary != before.primary || id != before.id)) {
        await (_changeOver ??= Completer<void>()).future;
        return list();
      }
    }
    return AccountList(
      accounts: accounts,
      // An Open WebUI account parked for a LibreChat one in charge is not
      // in use, even while its id is still being let go of.
      activeAccountId:
          primary == PrimaryAccount.libreChat && !adding
          ? null
          : activeId,
      addingAccount:
          _container.read(accountAdditionOriginProvider) != null || adding,
      libreChatAccounts: libreChat.accounts,
      unreadLibreChatAccounts: libreChat.unread,
      primary: primary,
      activeLibreChatAccountId: libreChat.activeId,
      libreChatSession: _libreChatSession(),
      inCharge: _nameInCharge(
        primary == PrimaryAccount.openWebUi
            ? (
                primary: primary,
                id: activeId,
                hasSession: entries.any((e) => e.isActive && e.hasSession),
                session: _container.read(openWebUiSessionKeyProvider),
              )
            : libreChat.known
            ? (
                primary: primary,
                id: libreChat.activeId,
                hasSession: _hasLibreChatSession(libreChat.activeId),
                session: null,
              )
            : null,
      ),
    );
  }

  /// Names who a change put in charge as it ends: the next one can begin, and
  /// go back, before a window asks, and there and back is two changes.
  void _nameChange() {
    final before = _owner;
    final id = _container.read(primaryAccountProvider).id;
    final primary = _primary();
    if (before == null ||
        id == null ||
        (id == before.id && primary == before.primary)) {
      return;
    }
    _inCharge = _uuid.v4();
    // Whether it is signed in, and since when, the next list says.
    _owner = (primary: primary, id: id, hasSession: null, session: null);
  }

  /// The windows' word for [now], null where it can't be told. The word stays
  /// over what can't be told, and while a change is under way: nobody in charge
  /// on the way is part of the one change, or of none.
  String _nameInCharge(_InCharge? now) {
    final before = _owner;
    if (before != null &&
        (now == null || _container.read(accountChangeUnderWayProvider))) {
      return _inCharge;
    }
    if (now == null) return '';
    bool stays(Object? was, Object? isNow) =>
        was == null || isNow == null || was == isNow;
    final same =
        before != null &&
        before.primary == now.primary &&
        before.id == now.id &&
        stays(before.hasSession, now.hasSession) &&
        stays(before.session, now.session);
    if (!same) _inCharge = _uuid.v4();
    _owner = (
      primary: now.primary,
      id: now.id,
      hasSession: now.hasSession ?? (same ? before.hasSession : null),
      session: now.session ?? (same ? before.session : null),
    );
    return _inCharge;
  }

  /// Whether the LibreChat account in charge, [accountId], has a session, as
  /// the one in use says: a credential store that can't be read ends none, and
  /// one read again, as after a sign-in, isn't known to have none.
  bool? _hasLibreChatSession(String? accountId) =>
      switch (_container.read(libreChatSessionProvider)) {
        AsyncData(value: LibreChatSignedInState(:final account))
            when account.id == accountId =>
          true,
        AsyncData(value: LibreChatNeedsSignIn(:final account), isLoading: false)
            when account.id == accountId =>
          false,
        _ => null,
      };

  PrimaryAccount _primary() =>
      _container.read(backend.primaryAccountKindProvider) ==
          backend.PrimaryAccountKind.libreChat
      ? PrimaryAccount.libreChat
      : PrimaryAccount.openWebUi;

  /// The saved LibreChat accounts, newest-used first, as the phone's
  /// Accounts page lists them.
  Future<_LibreChatAccounts> _libreChatAccounts() async {
    final LibreChatRegistry registry;
    try {
      registry = await readSettled(
        _container,
        libreChatRegistryProvider.future,
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'librechat-registry-unread',
        scope: 'daemon/accounts',
        data: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
      return (
        accounts: const <LibreChatAccountSummary>[],
        unread: const <LibreChatUnreadAccountSummary>[],
        activeId: null,
        known: false,
      );
    }
    final store = _container.read(libreChatRegistryStoreProvider);
    final sorted = [...registry.accounts]
      ..sort(
        (a, b) => (b.lastUsedAt ?? DateTime(0)).compareTo(
          a.lastUsedAt ?? DateTime(0),
        ),
      );
    final sessions = await Future.wait<bool>(
      sorted.map((account) async {
        try {
          return await store.sessionStore(account.sessionId).read() != null;
        } on Object {
          // Unreadable reads as needing a sign-in, as the core treats it.
          return false;
        }
      }),
    );
    final accounts = <LibreChatAccountSummary>[
      for (var index = 0; index < sorted.length; index++)
        () {
          final account = sorted[index];
          final name = account.displayName.trim();
          return LibreChatAccountSummary(
            id: account.id,
            baseUrl: account.server.baseUrl,
            title: libreChatServerName(account, accounts: sorted),
            user: name.isEmpty && account.email == null
                ? null
                : AccountUser(
                    name: name.isEmpty ? null : name,
                    email: account.email,
                    greetingName: _greets(name),
                  ),
            isActive: account.id == registry.activeId,
            hasSession: sessions[index],
            lastUsedMs: account.lastUsedAt?.millisecondsSinceEpoch,
            tailscaleRouting: account.server.tailscaleRouting.storageValue,
          );
        }(),
    ];
    return (
      accounts: accounts,
      unread: [
        for (final entry in registry.unread)
          LibreChatUnreadAccountSummary(id: entry.id, host: entry.host),
      ],
      activeId: registry.activeId,
      known: true,
    );
  }

  LibreChatSessionPhase _libreChatSession() =>
      switch (_container.read(libreChatSessionProvider)) {
        AsyncData(value: LibreChatSignedInState()) =>
          LibreChatSessionPhase.signedIn,
        // Not while it is read again, as after a sign-in: the router waits
        // too (`libreChatAuthNavigationStateProvider`).
        AsyncData(value: LibreChatNeedsSignIn(), isLoading: false) ||
        AsyncError(isLoading: false) => LibreChatSessionPhase.needsSignIn,
        AsyncData(value: LibreChatNoAccount(), isLoading: false) =>
          LibreChatSessionPhase.none,
        _ => LibreChatSessionPhase.loading,
      };

  /// Puts LibreChat account [accountId] in charge of the chats, parking
  /// Open WebUI: the core's switch, as the phone's account rows and sign-in
  /// use it. Refused while an answer is being written, unless [force].
  ///
  /// A switch bound to the account it was asked under passes [scope]; a
  /// sign-in also passes [stillCurrent]. Both are asked after every wait
  /// here and at the core switch's turn, before anything changes;
  /// [stillCurrent] again inside the switch, last just before the account
  /// is put in charge. A change superseded by then switches nothing and
  /// this throws [AccountChangeSuperseded].
  Future<AccountChangeResult> useLibreChat(
    String accountId, {
    bool force = false,
    AccountScope? scope,
    bool Function()? stillCurrent,
  }) => _during(() async {
    // All read, and the switch asked for, before anything is awaited: the
    // switches run in the order the accounts were picked.
    final asked = AccountScope.capture(_container);
    final addition = _libreChatAddition;
    final wasInCharge =
        _primary() == PrimaryAccount.libreChat &&
        _container.read(activeLibreChatAccountProvider)?.id == accountId;
    AccountLeaving? leaving;
    final result = await _container
        .read(primaryAccountSwitcherProvider)
        .useLibreChat(
          accountId,
          force: true,
          leaving: addition?.accountId,
          mayLeave: () async =>
              (leaving = await _leave(force: force)) == null,
          stillFrom: scope == null ? null : () => scope.isCurrent,
          stillCurrent: stillCurrent,
        );
    if (result == PrimarySwitchResult.done) {
      _ended(addition);
      await endDemo(_container);
    }
    if (wasInCharge && asked.isCurrent) {
      return _result(AccountChangeOutcome.alreadyActive, announce: true);
    }
    return _libreChatResult(result, accountId, leaving: leaving);
  });

  Future<AccountChangeResult> _libreChatResult(
    PrimarySwitchResult result,
    String accountId, {
    AccountLeaving? leaving,
  }) async => _result(switch (result) {
    PrimarySwitchResult.done => await _libreChatSettled(),
    PrimarySwitchResult.blockedByActiveReply =>
      AccountChangeOutcome.blockedByActiveReply,
    PrimarySwitchResult.unknownAccount => throw _noSuchAccount(accountId),
  }, announce: result == PrimarySwitchResult.done, leaving: leaving);

  static RpcError _noSuchAccount(String accountId) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: <String, String>{'accountId': accountId},
    debugMessage: 'no saved account with that id',
  );

  /// The addition begun from LibreChat is open while its account is the Open
  /// WebUI account in use, whoever changed that.
  Future<bool> _addingFromLibreChat() async {
    final active = await _container
        .read(optimizedStorageServiceProvider)
        .getEffectiveActiveServerId();
    return active != null && active == _libreChatAddition?.accountId;
  }

  /// Forgets [addition], unless another has begun: its account can be in use
  /// again later, and is not being added then.
  void _ended(_LibreChatAddition? addition) {
    if (identical(_libreChatAddition, addition)) _libreChatAddition = null;
  }

  /// Whether the LibreChat account now in charge is signed in, once its
  /// saved session has been read (briefly waited for).
  Future<AccountChangeOutcome> _libreChatSettled() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      switch (_libreChatSession()) {
        case LibreChatSessionPhase.signedIn:
          return AccountChangeOutcome.done;
        case LibreChatSessionPhase.needsSignIn:
          return AccountChangeOutcome.needsSignIn;
        case LibreChatSessionPhase.none:
        case LibreChatSessionPhase.loading:
          await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    return AccountChangeOutcome.done;
  }

  /// Signs out of LibreChat account [accountId] with its local chats; the
  /// next account takes over when it was in charge (the core's hand-over:
  /// the LibreChat account used last, else an Open WebUI account, else the
  /// backend is chosen again).
  Future<AccountChangeResult> _removeLibreChat(
    String accountId, {
    required bool force,
  }) async {
    final inCharge =
        _primary() == PrimaryAccount.libreChat &&
        _container.read(activeLibreChatAccountProvider)?.id == accountId;
    if (inCharge) {
      if (await _leave(force: force, signsOut: true) case final leaving?) {
        return _blocked(leaving);
      }
    }
    await _container
        .read(primaryAccountSwitcherProvider)
        .signOutOfLibreChat(accountId);
    return _result(AccountChangeOutcome.done, announce: true);
  }

  /// Begins adding an account on [request]'s server: a new account there
  /// becomes active, signed out, for `auth.login*` to sign in to. The account
  /// it was added from keeps its session, for [cancelAdd] to go back to.
  ///
  /// Bound to the account in charge when it was asked: once another one
  /// is (another window switched meanwhile), it stops no reply and adds
  /// nothing. Refused the same way when the addition ended, or was
  /// overtaken, before its account was selected.
  Future<AccountChangeResult> add(AddAccount request) =>
      _during(() => _add(request));

  Future<AccountChangeResult> _add(AddAccount request) async {
    final scope = AccountScope.capture(_container);
    final draft = request.server;
    // Add Account on This Server: its first address, as it is saved.
    final onServer = request.serverId == null
        ? null
        : await _firstAddressOf(request.serverId!);
    final url = onServer?.url ?? ServersService.validateUrl(draft.url);
    final name = onServer?.name ?? ServersService.validateName(draft.name);
    scope.require('an account addition stops replies');
    final activeId = _container.read(settledActiveAccountIdProvider);
    // Added while a LibreChat account owns the chats: its sign-in shows
    // (the window routes on the addition), and Cancel goes back to it.
    final fromLibreChat = _primary() == PrimaryAccount.libreChat
        ? _container.read(activeLibreChatAccountProvider)?.id
        : null;
    if (activeId != null || fromLibreChat != null) {
      if (await _leave(force: request.force) case final leaving?) {
        return _blocked(leaving);
      }
    }
    // The server's first address as saved now, after the wait above; and,
    // when the selection is written, that address must still be the
    // server's first, or the account would join through another one, or
    // become a server of its own (another window moved or removed it).
    final joined = request.serverId == null
        ? null
        : await _firstAddressOf(request.serverId!);
    scope.require('an account addition begins');
    var moved = false;
    bool joins(OpenWebUiRegistry stored) {
      final still =
          stored
              .server(request.serverId!)
              ?.endpoints
              .firstOrNull
              ?.carries(joined!) ??
          false;
      if (!still) moved = true;
      return still;
    }

    final config =
        joined ??
        ServersService.configOf(
          draft,
          id: _uuid.v4(),
          name: name,
          url: url,
        ).copyWith(isActive: true);
    // With an account in use this is an addition, which the core tracks so a
    // sign-in screen can go back to that account; the very first account is
    // simply the account.
    final addition = _container.read(accountAdditionOriginProvider.notifier);
    bool Function()? stillAdding;
    void Function()? endAddition;
    if (activeId != null) {
      addition.begin(PrimaryAccountRef.openWebUi(activeId));
      stillAdding = addition.stillInProgress();
      endAddition = addition.endLater();
    }
    // Ends this addition alone: never one begun after it, from the same
    // account included, which it gave way to.
    void giveUp() => endAddition?.call();

    final bool selected;
    try {
      selected = await _container
          .read(primaryAccountSwitcherProvider)
          .selectUnauthenticatedOpenWebUi(
            config,
            canCommit: stillAdding,
            joins: joined == null ? null : joins,
          );
    } on OpenWebUiWebSignInException catch (error) {
      giveUp();
      throw RpcError(
        code: ConduitErrorCodes.signInFailed,
        args: <String, String>{'reason': error.failure.name},
      );
    } on Object catch (error) {
      giveUp();
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        args: <String, String>{'detail': '$error'},
        debugMessage: 'could not add the account: $error',
      );
    }
    if (moved) {
      giveUp();
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'serverId': request.serverId!},
        debugMessage:
            "the server's first address changed while the account was "
            'added: add it again',
      );
    }
    if (!selected) {
      giveUp();
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the addition ended before its account was selected',
      );
    }
    if (fromLibreChat != null) {
      _libreChatAddition = _LibreChatAddition(config.id, from: fromLibreChat);
    }
    await endDemo(_container, added: config.id);
    _container.invalidate(openWebUiAccountsProvider);
    return _result(AccountChangeOutcome.needsSignIn, announce: true);
  }

  /// A new account's connection on the saved server [serverId]: its first
  /// address with that address's headers and certificates, as the phone's
  /// Add Account on This Server fills its form. Not the proxy cookie an
  /// account keeps there: that is the account's own.
  Future<ServerConfig> _firstAddressOf(String serverId) async {
    final registry = await _container
        .read(optimizedStorageServiceProvider)
        .getOpenWebUiRegistryStrict();
    final server = registry.server(serverId);
    if (server == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'serverId': serverId},
        debugMessage: 'no saved server with that id',
      );
    }
    final endpoint = server.endpoints.first;
    return ServerConfig(
      id: _uuid.v4(),
      name: server.name,
      url: endpoint.url,
      customHeaders: <String, String>{
        for (final header in endpoint.customHeaders.entries)
          if (!isCapturedSessionHeader(header.key)) header.key: header.value,
      },
      isActive: true,
      allowSelfSignedCertificates: endpoint.allowSelfSignedCertificates,
      mtlsCertificateChainPem: endpoint.mtlsCertificateChainPem,
      mtlsCertificateLabel: endpoint.mtlsCertificateLabel,
      mtlsPrivateKeyPem: endpoint.mtlsPrivateKeyPem,
      mtlsPrivateKeyLabel: endpoint.mtlsPrivateKeyLabel,
      mtlsPrivateKeyPassword: endpoint.mtlsPrivateKeyPassword,
      tailscaleRouting: endpoint.tailscaleRouting,
    );
  }

  /// Leaves an addition whose sign-in has not finished: the new account is
  /// dropped and the one it was added from is active again.
  Future<AccountChangeResult> cancelAdd() async {
    if (_libreChatAddition case final addition?) {
      final result = await _container
          .read(primaryAccountSwitcherProvider)
          .cancelAddition(
            addition.accountId,
            backTo: addition.from,
            stillAdding: () => identical(_libreChatAddition, addition),
          );
      if (result != null) {
        _ended(addition);
        return _libreChatResult(result, addition.from);
      }
    }
    final origin = _container.read(accountAdditionOriginProvider);
    if (origin == null) return _result(AccountChangeOutcome.unchanged);
    final left = await _container
        .read(primaryAccountSwitcherProvider)
        .abandonPendingSignIn();
    if (!left) {
      // Nothing to drop -- the sign-in finished, or the account added from
      // is still the active one -- so the addition just ends.
      _container.read(accountAdditionOriginProvider.notifier).end(origin);
      return _result(AccountChangeOutcome.unchanged, announce: true);
    }
    _container.read(accountAdditionOriginProvider.notifier).end(origin);
    return _result(AccountChangeOutcome.done, announce: true);
  }

  /// Switches to [request]'s account.
  ///
  /// A forced switch (it stops the answer being written in the account it
  /// leaves) must name the account the user was asked over (`askedOver`),
  /// and is bound to it: refused when another account is in charge as it
  /// arrives, after each wait here, and at its turn in the switch queue,
  /// before anything is stopped or changed. A plain switch, which stops
  /// nothing, goes ahead from whichever account is in charge.
  Future<AccountChangeResult> switchTo(AccountRef request) =>
      _during(() => _switchTo(request));

  Future<AccountChangeResult> _switchTo(AccountRef request) async {
    // Before anything is awaited: the account in charge as it came in.
    final scope = AccountScope.capture(_container);
    final askedOver = request.askedOver;
    if (request.force && askedOver == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: const <String, String>{'reason': 'askedOver'},
        debugMessage:
            'a forced switch to ${request.accountId} names the account it '
            'was asked over',
      );
    }
    final bound = askedOver == null ? null : scope;
    final refused = RpcError(
      code: ConduitErrorCodes.sessionExpired,
      args: const <String, String>{'reason': 'account'},
      debugMessage:
          'the switch to ${request.accountId} was asked over another '
          'account than the one in charge',
    );
    if (bound != null && bound.primary?.id != askedOver) throw refused;
    try {
      if (LibreChatAccount.isLibreChatAccountId(request.accountId)) {
        return await useLibreChat(
          request.accountId,
          force: request.force,
          scope: bound,
        );
      }
      final addition = _libreChatAddition;
      AccountLeaving? leaving;
      final result = await _container
          .read(primaryAccountSwitcherProvider)
          .switchOpenWebUi(
            request.accountId,
            force: request.force,
            mayLeave: () async =>
                _primary() == PrimaryAccount.openWebUi &&
                    _container.read(settledActiveAccountIdProvider) ==
                        request.accountId ||
                (leaving = await _leave(force: request.force)) == null,
            stillFrom: bound == null ? null : () => bound.isCurrent,
          );
      if (result == OpenWebUiAccountChangeResult.blockedByActiveReply) {
        return await _blocked(leaving);
      }
      if (addition?.accountId != request.accountId) _ended(addition);
      return await _result(await _settled(_outcome(result)), announce: true);
    } on AccountNotSaved {
      throw _noSuchAccount(request.accountId);
    } on AccountChangeSuperseded {
      // Another account took charge while it waited its turn.
      throw refused;
    }
  }

  /// Signs out of [request]'s account and removes it with its local data,
  /// handing over to the next account when it was the active one.
  Future<AccountChangeResult> remove(AccountRef request) => _container
      .read(replyStopsProvider)
      .inOneLeave(() => _remove(request));

  Future<AccountChangeResult> _remove(AccountRef request) async {
    if (LibreChatAccount.isLibreChatAccountId(request.accountId)) {
      return _removeLibreChat(request.accountId, force: request.force);
    }
    if (LibreChatUnreadAccount.isUnreadId(request.accountId)) {
      await _container
          .read(libreChatAccountsProvider)
          .removeUnread(request.accountId);
      return _result(AccountChangeOutcome.done, announce: true);
    }
    await _requireAccount(request.accountId);
    final activeId = _container.read(settledActiveAccountIdProvider);
    if (activeId == request.accountId) {
      if (await _leave(force: request.force, signsOut: true)
          case final leaving?) {
        return _blocked(leaving);
      }
    }
    final outcome = await _container
        .read(primaryAccountSwitcherProvider)
        .signOutOfOpenWebUi(request.accountId, force: request.force);
    if (outcome != OpenWebUiAccountChangeResult.blockedByActiveReply) {
      await backToDemoWithout(_container, request.accountId);
    }
    return _result(await _settled(_outcome(outcome)), announce: true);
  }

  /// What signing out deletes that no server has. LibreChat's servers have all
  /// of their accounts' chats.
  Future<KeptOnlyHereDto> keptOnlyHere(KeptOnlyHereQuery query) async {
    final reader = _container.read(keptOnlyHereProvider.notifier);
    final accountId = query.accountId;
    final found = accountId == null
        ? await reader.ofAccounts()
        : await reader.ofAccount(accountId);
    return KeptOnlyHereDto(chats: found.chats, notes: found.notes);
  }

  /// Signs out of the active account, as mobile's Sign out does: the next
  /// account takes over, and the others keep their sessions and data.
  Future<AccountChangeResult> signOut(AccountSignOut request) async {
    if (_primary() == PrimaryAccount.libreChat) {
      final active = _container.read(activeLibreChatAccountProvider);
      if (active != null) {
        return remove(AccountRef(accountId: active.id, force: request.force));
      }
    }
    final storage = _container.read(optimizedStorageServiceProvider);
    final activeId = await storage.getEffectiveActiveServerId();
    if (activeId == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'no Open WebUI account is in use',
      );
    }
    return remove(AccountRef(accountId: activeId, force: request.force));
  }

  /// Runs [change], which can leave the account: the drafts that take what
  /// waits there ([_leave]) are as before when it stays.
  Future<T> _during<T>(Future<T> Function() change) =>
      waiting?.during(change) ?? change();

  bool _answering() {
    if (turns?.answersAnAccountChangeEnds ?? false) return true;
    try {
      return _container.read(accountChangeReplyGuardProvider)();
    } on Object {
      return false;
    }
  }

  /// What the user is to be asked about before the active account is left:
  /// null when no answer the change would end is being written and no message
  /// that waits is lost. An answer in a chat kept on this device runs on
  /// through the change and is not asked about. The controller asks the same of
  /// the root's own chat and of the chat scopes.
  AccountLeaving? leavingEnds({bool signsOut = false}) {
    final waits = waiting?.now ?? (kept: false, lost: false);
    final leaving = AccountLeaving(
      answering: _answering(),
      keepsQueued: waits.kept && !signsOut,
      losesQueued: waits.lost || waits.kept && signsOut,
    );
    return leaving.answering || leaving.losesQueued ? leaving : null;
  }

  /// Makes the active account ready to be left. Null once it is: nothing is to
  /// be asked about ([leavingEnds]), or [force] was given, in which case the
  /// daemon's answers are stopped first, their words kept.
  ///
  /// What waits goes to its chats' drafts, before an answer is stopped: when
  /// that fails, this does, with nothing changed. [signsOut] deletes them.
  Future<AccountLeaving?> _leave({
    required bool force,
    bool signsOut = false,
  }) async {
    if (!force) {
      if (leavingEnds(signsOut: signsOut) case final leaving?) return leaving;
    }
    if (!signsOut) await waiting?.keep();
    if (!force) return null;
    // Before the wait for the answers: a call listens on meanwhile.
    _container.read(endAccountCallsProvider)(
      AccountChange.chatsAccount,
      deletes: signsOut,
    );
    await turns?.stopAnswersAnAccountChangeEnds();
    // Queued before its answer stopped.
    if (!signsOut) await waiting?.keep();
    return null;
  }

  Future<AccountChangeResult> _blocked(AccountLeaving? leaving) =>
      _result(AccountChangeOutcome.blockedByActiveReply, leaving: leaving);

  Future<void> _requireAccount(String accountId) async {
    final entries = await readSettled(
      _container,
      openWebUiAccountsProvider.future,
    );
    if (!entries.any((entry) => entry.id == accountId)) {
      throw _noSuchAccount(accountId);
    }
  }

  /// An Open WebUI account added from LibreChat signed in: Open WebUI owns
  /// the chats now, as a sign-in on the phone makes it.
  Future<void> _endLibreChatAddition() async {
    final addition = _libreChatAddition;
    if (addition == null) return;
    try {
      await _during(() async {
        await waiting?.keep();
        await _container
            .read(primaryAccountSwitcherProvider)
            .openWebUiSignedIn(addition.accountId);
      });
    } on Object catch (error) {
      DebugLogger.warning(
        'librechat-addition-prefer-failed',
        scope: 'daemon/accounts',
        data: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
    }
    _ended(addition);
    _announceSoon();
  }

  /// Ends an addition whose sign-in has finished: the account it added is
  /// active and signed in, so there is nothing left to cancel.
  void _endFinishedAddition() {
    final origin = _container.read(accountAdditionOriginProvider);
    if (origin == null) return;
    final active = _container.read(settledActiveAccountIdProvider);
    if (active != null && origin != PrimaryAccountRef.openWebUi(active)) {
      _container.read(accountAdditionOriginProvider.notifier).end(origin);
    }
  }

  /// [outcome] once the account change has settled.
  ///
  /// The core reports whether the account now active is signed in at the
  /// moment the change returns, which can be while that account's saved
  /// session is still being checked: a switch to a signed-in account came
  /// back as "needs a sign-in" a moment before it was signed in. So a
  /// sign-in is waited for, briefly. And with no account left there is
  /// nothing to sign in to: the change is simply done.
  Future<AccountChangeOutcome> _settled(AccountChangeOutcome outcome) async {
    if (outcome != AccountChangeOutcome.needsSignIn) return outcome;
    final storage = _container.read(optimizedStorageServiceProvider);
    if (await storage.getEffectiveActiveServerId() == null) {
      return AccountChangeOutcome.done;
    }
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      final state = _container.read(authStateManagerProvider);
      final value = state.asData?.value;
      if (!state.isLoading &&
          value != null &&
          !value.isLoading &&
          value.status != AuthStatus.loading) {
        return value.isAuthenticated ? AccountChangeOutcome.done : outcome;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return outcome;
  }

  Future<AccountChangeResult> _result(
    AccountChangeOutcome outcome, {
    bool announce = false,
    AccountLeaving? leaving,
  }) async {
    final accounts = await list();
    if (announce) _announce(accounts);
    return AccountChangeResult(
      outcome: outcome,
      accounts: accounts,
      leaving: outcome == AccountChangeOutcome.blockedByActiveReply
          ? leaving
          : null,
    );
  }

  void _announceSoon() {
    if (_announceScheduled) return;
    _announceScheduled = true;
    scheduleMicrotask(() async {
      if (_disposed) return;
      await _controller.settled;
      _announceScheduled = false;
      if (_disposed) return;
      try {
        _announce(await list());
      } on Object catch (error) {
        DebugLogger.warning(
          'accounts-announce-failed',
          scope: 'daemon/accounts',
          data: <String, Object?>{'errorType': error.runtimeType.toString()},
        );
      }
    });
  }

  /// Tells every window, once per distinct state, so a change seen through
  /// two paths (the call and the listener) is announced once.
  void _announce(AccountList accounts) {
    if (_disposed) return;
    final signature = <String>[
      accounts.inCharge,
      accounts.activeAccountId ?? '',
      '${accounts.addingAccount}',
      for (final account in accounts.accounts)
        '${account.id}:${account.hasSession}:${account.user?.name ?? ''}'
            ':${account.connection.name}',
      accounts.primary.name,
      accounts.activeLibreChatAccountId ?? '',
      accounts.libreChatSession.name,
      for (final account in accounts.libreChatAccounts)
        '${account.id}:${account.hasSession}:${account.user?.name ?? ''}'
            ':${account.tailscaleRouting}:${account.title}',
      for (final entry in accounts.unreadLibreChatAccounts) entry.id,
    ].join('|');
    if (signature == _lastAnnounced) return;
    _lastAnnounced = signature;
    _events.emit(
      ConduitEventSpecs.accountsChanged,
      AccountsChanged(
        activeAccountId: accounts.activeAccountId,
        inCharge: accounts.inCharge,
      ),
    );
  }

  static AccountChangeOutcome _outcome(OpenWebUiAccountChangeResult result) =>
      switch (result) {
        OpenWebUiAccountChangeResult.done => AccountChangeOutcome.done,
        OpenWebUiAccountChangeResult.needsSignIn =>
          AccountChangeOutcome.needsSignIn,
        OpenWebUiAccountChangeResult.alreadyActive =>
          AccountChangeOutcome.alreadyActive,
        OpenWebUiAccountChangeResult.blockedByActiveReply =>
          AccountChangeOutcome.blockedByActiveReply,
      };
}

String? _greets(String displayName) {
  final name = deriveGreetingName(displayName);
  return name.isEmpty ? null : name;
}

final class _LibreChatAddition {
  _LibreChatAddition(this.accountId, {required this.from});

  final String accountId;
  final String from;
}

typedef _LibreChatAccounts = ({
  List<LibreChatAccountSummary> accounts,
  List<LibreChatUnreadAccountSummary> unread,
  String? activeId,
  bool known,
});
