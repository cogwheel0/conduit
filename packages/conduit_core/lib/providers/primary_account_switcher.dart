import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushSignOutHookProvider;
import 'package:conduit_core/providers/account_change_chats.dart'
    show AccountChange;
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, openWebUiAccountsProvider;
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// How a change of the primary account went.
enum PrimarySwitchResult {
  /// The account now owns the Chats tab.
  done,

  /// A reply is still being written; ask, then call again with `force`.
  blockedByActiveReply,

  /// The account to switch to is not saved here.
  unknownAccount,
}

/// The picked account is no longer saved here.
final class AccountNotSaved implements Exception {
  const AccountNotSaved();

  @override
  String toString() => 'AccountNotSaved';
}

/// Makes a pick of an account through [change], asking [confirmStopReply]
/// once when it would stop a reply still being written ([blocked]). Returns
/// null when the user kept the reply.
///
/// A yes is about the account [inCharge] as the reply was in the way: with
/// another one in charge by the pick's turn it is no answer, and
/// [AccountChangeSuperseded] is thrown before anything stops.
Future<R?> pickAccountConfirming<R extends Object>(
  Future<R> Function({required bool force, bool Function()? stillFrom})
  change, {
  required R blocked,
  required PrimaryAccountRef Function() inCharge,
  required Future<bool> Function() confirmStopReply,
}) async {
  final result = await change(force: false);
  if (result != blocked) return result;
  final from = inCharge();
  if (!await confirmStopReply()) return null;
  if (inCharge() != from) throw const AccountChangeSuperseded();
  // Asked again at the pick's turn: one ahead of it may still change that.
  return change(force: true, stillFrom: () => inCharge() == from);
}

final primaryAccountSwitcherProvider = Provider<PrimaryAccountSwitcher>(
  PrimaryAccountSwitcher.new,
);

/// How long routing waits for [primaryBootRecoveryProvider]. Taking up an
/// Open WebUI session can wait on its server; past this, routing goes on
/// and the recovery moves it again when it lands.
const Duration _bootRecoveryRoutingWait = Duration(seconds: 10);

/// How long a change waits, once it is made, for the account it ended on to
/// be read again.
const Duration _settledReadLimit = Duration(seconds: 10);

/// Startup's one run of [PrimaryAccountSwitcher.recoverAtStart]. One that
/// fails is logged and leaves the accounts as they are.
final primaryBootRecoveryProvider = FutureProvider<void>((ref) async {
  final recovery = ref
      .read(primaryAccountSwitcherProvider)
      .recoverAtStart()
      .catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'primary-boot-recovery-failed',
          scope: 'accounts/primary',
          error: error,
          stackTrace: stackTrace,
        );
      });
  await recovery.timeout(
    _bootRecoveryRoutingWait,
    onTimeout: () => DebugLogger.warning(
      'primary-boot-recovery-slow',
      scope: 'accounts/primary',
    ),
  );
});

/// Whether routing holds the splash screen for startup's recovery of the
/// primary account, so it never picks an account that a switch cut short
/// left half-moved. Only a change left unfinished, a parked Open WebUI, or an
/// account that may never have signed in gives the recovery anything to do;
/// otherwise routing does not wait.
final primaryBootRecoveryPendingProvider = Provider<bool>((ref) {
  final unsettled =
      PrimarySwitchIntent.read() != null ||
      (PreferencesStore.getBool(PreferenceKeys.openWebUiParked) ?? false) ||
      _activeWasNeverUsed(ref);
  return unsettled && ref.watch(primaryBootRecoveryProvider).isLoading;
});

/// Whether the active Open WebUI account was never in use, as far as its summary
/// tells: the app can have ended as it was being added. Storage knows whether it
/// has signed in.
bool _activeWasNeverUsed(Ref ref) {
  final active = PreferencesStore.getString(PreferenceKeys.activeServerId);
  return active != null &&
      !ref.read(openWebUiAccountSummariesProvider).containsKey(active);
}

/// Moves the Chats tab between an Open WebUI account and a LibreChat one.
///
/// Leaving Open WebUI parks it: its session goes to the per-account vault
/// and its database closes, both intact, so switching back takes them up
/// again without a sign-in. Leaving LibreChat needs nothing parked: its
/// accounts keep their own sessions and databases, and the active one stays
/// active for when LibreChat is primary again.
///
/// Each switch writes its intent first and clears it once the target has
/// settled, so a crash in between is finished or undone by
/// [recoverAtStart] and the app never comes up with no account in charge.
///
/// Switches run one at a time, in the order they were asked for: one that
/// read where the tab stood while another was moving it would undo it. So
/// everything that changes who has the chats is asked of it: a switch, a
/// backend without accounts ([chooseBackend]), a sign-out with its hand-over,
/// and an account added, signed in or left. What one reads at its turn holds
/// until it is done. None waits here for a server to end a session: that is
/// asked once the account is gone from this device.
final class PrimaryAccountSwitcher {
  PrimaryAccountSwitcher(this._ref);

  final Ref _ref;
  Future<void> _lastSwitch = Future<void>.value();

  Future<T> _afterLastSwitch<T>(Future<T> Function() run) {
    final next = _lastSwitch.then(
      (_) => _ref.read(accountChangeUnderWayProvider.notifier).during(() async {
        try {
          return await _ref.read(replyStopsProvider).inOneLeave(run);
        } finally {
          // The next one, and whoever asks who is in charge once this is
          // done, reads the account it ended on, and routing the sign-in saved
          // for it: until then it shows the loading page. Storage that does
          // not answer holds nobody else up.
          await _ref
              .read(activeServerProvider.future)
              .then<void>((_) {}, onError: (Object _) {})
              .then<Object?>(
                (_) => switch (_ref.read(primaryAccountKindProvider)) {
                  PrimaryAccountKind.openWebUi => _ref.read(
                    authStateManagerProvider.future,
                  ),
                  PrimaryAccountKind.libreChat => _ref.read(
                    libreChatSessionProvider.future,
                  ),
                },
              )
              .then<void>((_) {}, onError: (Object _) {})
              .timeout(_settledReadLimit, onTimeout: () {});
        }
      }),
    );
    _lastSwitch = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Makes [backend] the preferred one, as a page that sets up Direct, an
  /// Apple model or Hermes does, or [PreferredBackend.unset] once the last of
  /// them is gone. With [from], only while that is still the preferred one at
  /// its turn. Returns whether it was set.
  Future<bool> chooseBackend(
    PreferredBackend backend, {
    PreferredBackend? from,
  }) => _afterLastSwitch(() async {
    if (from != null && _ref.read(preferredBackendProvider) != from) {
      return false;
    }
    await _ref.read(preferredBackendProvider.notifier).set(backend);
    return true;
  });

  /// Open WebUI account [accountId] signed in: it has the chats, unless Direct
  /// has them, which an Open WebUI account joins, or a switch asked for before
  /// left that account.
  Future<void> openWebUiSignedIn(String accountId) =>
      _afterLastSwitch(() async {
        noWayBackToDemo(_ref.container);
        if (!await _isActiveOpenWebUi(accountId) ||
            _ref.read(preferredBackendProvider) == PreferredBackend.direct) {
          return;
        }
        await _ref
            .read(preferredBackendProvider.notifier)
            .set(PreferredBackend.owui);
      });

  /// Signs out of Open WebUI account [accountId] and removes it: see
  /// [OpenWebUiAccountsController.signOut]. Only what its server does with its
  /// push subscription is waited for before its turn, while the session still
  /// works: bounded, and never throws. There it would hold up every change
  /// behind it; so an account that stays after all, a reply having begun
  /// meanwhile, subscribes again.
  Future<OpenWebUiAccountChangeResult> signOutOfOpenWebUi(
    String accountId, {
    bool force = false,
  }) async {
    Future<OpenWebUiAccountChangeResult> signOut() => _afterLastSwitch(
      () => _ref
          .read(openWebUiAccountsControllerProvider)
          .signOut(accountId, force: force),
    );
    final push = _ref.read(pushSignOutHookProvider);
    if (!push.inUse) return signOut();
    if (!force &&
        await _isActiveOpenWebUi(accountId) &&
        _ref.read(accountChangeReplyGuardProvider)()) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    await push.beforeOpenWebUiSignOut(accountId);
    var stays = true;
    try {
      final result = await signOut();
      stays = result == OpenWebUiAccountChangeResult.blockedByActiveReply;
      return result;
    } finally {
      if (stays) push.openWebUiStays(accountId);
    }
  }

  /// The account last chosen to sign in to since the app started: its sign-in may
  /// still be under way.
  String? _signingIn;

  /// Makes [config] the Open WebUI account to sign in to: see
  /// [AuthStateManager.selectUnauthenticatedServerConfig]. One not saved
  /// before is the account of the addition in progress, which Cancel may
  /// remove ([addedAccountProvider]). The demo ends for it.
  Future<bool> selectUnauthenticatedOpenWebUi(
    ServerConfig config, {
    bool Function()? canCommit,
    bool Function(OpenWebUiRegistry stored)? joins,
  }) {
    final stillAdding = _ref
        .read(accountAdditionOriginProvider.notifier)
        .stillInProgress();
    return _afterLastSwitch(() async {
      if (stillAdding()) {
        final saved = await _ref
            .read(optimizedStorageServiceProvider)
            .getOpenWebUiRegistryStrict();
        if (saved.account(config.id) == null && stillAdding()) {
          _ref.read(addedAccountProvider.notifier).set(config.id);
        }
      }
      await _ref.read(keepWaitingMessagesProvider)();
      _signingIn = config.id;
      return endingDemo(
        _ref.container,
        () => _ref
            .read(authStateManagerProvider.notifier)
            .selectUnauthenticatedServerConfig(
              config,
              canCommit: canCommit,
              joins: joins,
            ),
        took: (selected) => selected,
        added: config.id,
      );
    });
  }

  /// See [OpenWebUiAccountsController.dropPendingAccount].
  Future<bool> dropPendingOpenWebUi(String accountId) => _afterLastSwitch(
    () => _ref
        .read(openWebUiAccountsControllerProvider)
        .dropPendingAccount(accountId),
  );

  /// Leaves the addition in progress as this is asked, unless its account
  /// signed in, and ends it. Back to the account that has the chats at its
  /// turn, which need not be the one it began from: a LibreChat one keeps them
  /// ([cancelAddition]), and among Open WebUI's one takes over
  /// ([OpenWebUiAccountsController.abandonPendingSignIn]).
  Future<bool> abandonPendingSignIn() {
    final addition = _ref.read(accountAdditionOriginProvider.notifier);
    final stillInProgress = addition.stillInProgress();
    final endAddition = addition.endLater();
    return _afterLastSwitch(() async {
      if (!stillInProgress()) return false;
      final inCharge = _ref.read(primaryAccountProvider);
      final left = switch (inCharge) {
        PrimaryAccountRef(kind: PrimaryAccountKind.openWebUi) =>
          await _ref
              .read(openWebUiAccountsControllerProvider)
              .abandonPendingSignIn(),
        PrimaryAccountRef(:final id?) => await _abandonForLibreChat(
          id,
          stillInProgress,
        ),
        _ => false,
      };
      if (left) endAddition();
      return left;
    });
  }

  Future<bool> _abandonForLibreChat(
    String backTo,
    bool Function() stillInProgress,
  ) async {
    final added = _ref.read(addedAccountProvider);
    if (added == null) return false;
    final active = await _ref
        .read(optimizedStorageServiceProvider)
        .getEffectiveActiveServerId();
    // Put away, it is no longer signed in to: one whose sign-in came just
    // before stays saved, and the addition is over all the same.
    final putAway = active == null && added.putAway;
    if (!putAway && (active != added.id || await _signedInOnce(added.id))) {
      return false;
    }
    return await _cancelAddition(
          added.id,
          backTo: backTo,
          stillAdding: stillInProgress,
        ) !=
        null;
  }

  /// Runs [change], a switch to [to]. One that fails with [to] in charge
  /// already leaves it there; otherwise it goes back to who had the chats, or
  /// where they are gone, on to [to]. The failure is told, and somebody is in
  /// charge.
  Future<T> _orSomebodyInCharge<T>(
    PrimaryAccountRef to,
    Future<T> Function() change,
  ) async {
    final from = _ref.read(primaryAccountProvider);
    final backend = _ref.read(preferredBackendProvider);
    try {
      return await change();
    } on AccountChangeSuperseded {
      rethrow;
    } catch (error, stackTrace) {
      final there = await _isInCharge(to).catchError((Object _) => false);
      if (there || !await _putInCharge(from, backend: backend)) {
        await _putInCharge(to);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Puts [account] in charge after a switch failed, with [backend] preferred
  /// as it was, when it isn't already. False when it can't be: the switch's
  /// intent then stays, for the next start.
  Future<bool> _putInCharge(
    PrimaryAccountRef account, {
    PreferredBackend? backend,
  }) async {
    try {
      if (!await _isInCharge(account)) {
        if (account.id != null) {
          final accounts = await _ref
              .read(optimizedStorageServiceProvider)
              .getServerConfigsStrict();
          await _complete(account, accounts);
        }
      }
      if (backend != null && _ref.read(preferredBackendProvider) != backend) {
        await _preferBackend(backend);
      }
      if (!await _isInCharge(account)) return false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'primary-switch-undo-failed',
        scope: 'accounts/primary',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
    try {
      await PrimarySwitchIntent.clear();
    } catch (error, stackTrace) {
      // It is in charge all the same.
      DebugLogger.error(
        'primary-switch-intent-clear-failed',
        scope: 'accounts/primary',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return true;
  }

  /// Read where it is kept: a switch that failed leaves what is in memory
  /// behind. No account is in charge only with a backend that needs none.
  Future<bool> _isInCharge(PrimaryAccountRef account) async {
    if (_ref.read(primaryAccountKindProvider) != account.kind) return false;
    final id = account.id;
    if (id == null) {
      return switch (_ref.read(preferredBackendProvider)) {
        PreferredBackend.direct ||
        PreferredBackend.hermes ||
        PreferredBackend.unset => true,
        PreferredBackend.owui || PreferredBackend.libreChat => false,
      };
    }
    if (account.kind == PrimaryAccountKind.openWebUi) {
      return _isActiveOpenWebUi(id);
    }
    return (await _ref.read(libreChatRegistryProvider.future)).activeId == id;
  }

  /// Signs out of LibreChat account [accountId] with its local history. When
  /// it was in charge of the Chats tab, the most recently used other LibreChat
  /// account takes over, else an Open WebUI account, else the backend is
  /// chosen again. Returns whether it handed the tab over.
  Future<bool> signOutOfLibreChat(String accountId) =>
      _afterLastSwitch(() async {
        try {
          await _ref.read(libreChatAccountsProvider).signOut(accountId);
        } catch (_) {
          // It can fail with the account gone: somebody else is in charge.
          await _handOverUnclaimedTab();
          rethrow;
        }
        return _handOverUnclaimedTab();
      });

  /// Hands the Chats tab over when LibreChat has it with no account in charge.
  Future<bool> _handOverUnclaimedTab() async {
    final registry = await _ref.read(libreChatRegistryProvider.future);
    if (_ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat ||
        registry.active != null) {
      return false;
    }
    final libreChat = [...registry.accounts]
      ..sort(
        (a, b) => (b.lastUsedAt ?? DateTime(0)).compareTo(
          a.lastUsedAt ?? DateTime(0),
        ),
      );
    final openWebUi = libreChat.isEmpty
        ? await _ref.read(openWebUiAccountsProvider.future)
        : const [];
    final to = switch ((libreChat.firstOrNull?.id, openWebUi.firstOrNull?.id)) {
      (final id?, _) => PrimaryAccountRef(PrimaryAccountKind.libreChat, id),
      (_, final id?) => PrimaryAccountRef(PrimaryAccountKind.openWebUi, id),
      _ => null,
    };
    if (to == null) {
      await _ref
          .read(preferredBackendProvider.notifier)
          .set(PreferredBackend.unset);
      return true;
    }
    try {
      to.kind == PrimaryAccountKind.libreChat
          ? await _useLibreChat(to.id!, force: true)
          : await _useOpenWebUi(to.id!, force: true);
    } catch (_) {
      // There is nobody to go back to: tried once more.
      if (!await _putInCharge(to)) rethrow;
    }
    return true;
  }

  /// Makes LibreChat account [accountId] the primary account.
  ///
  /// [stillFrom] is asked at the switch's turn, once the switches before it
  /// are done and before anything changes: whether the account it was asked
  /// over is still the one in charge; and again once the replies are
  /// stopped. A sign-in step also passes [stillCurrent], asked then and
  /// after every wait of the switch: the intent, the park, putting the account in charge, and last after the
  /// backend preference is written. Answering false at any of them undoes
  /// what the switch changed so far (the preference, the active LibreChat
  /// account, Open WebUI's park) and the switch throws
  /// [AccountChangeSuperseded].
  ///
  /// [leaving] is the Open WebUI account being added while LibreChat has the
  /// chats: the switch parks it, so its sign-in cannot take them. That is
  /// part of the switch, also of one to the account already in charge: a
  /// switch refused, or one that fails there, leaves the addition open, and
  /// another account active by then is left alone.
  ///
  /// [mayLeave] is asked at the switch's turn too, when it changes who has
  /// the chats: a caller that has to wait before it can leave asks for the
  /// switch first, so the switches keep the order they were asked for in.
  Future<PrimarySwitchResult> useLibreChat(
    String accountId, {
    bool force = false,
    String? leaving,
    Future<bool> Function()? mayLeave,
    bool Function()? stillFrom,
    bool Function()? stillCurrent,
  }) {
    final endAddition = leaving == null
        ? null
        : _ref.read(accountAdditionOriginProvider.notifier).endLater();
    return _afterLastSwitch(
      () => endingDemo(
        _ref.container,
        () => _orSomebodyInCharge(
          PrimaryAccountRef(PrimaryAccountKind.libreChat, accountId),
          () => _useLibreChat(
            accountId,
            force: force,
            leaving: leaving,
            endAddition: endAddition,
            mayLeave: mayLeave,
            stillFrom: stillFrom,
            stillCurrent: stillCurrent,
          ),
        ),
        took: (result) => result == PrimarySwitchResult.done,
      ),
    );
  }

  /// Leaves [accountId], being added while LibreChat has the chats: it is
  /// signed out of and removed, and LibreChat account [backTo] is in charge.
  /// One that signed in just before stays saved, with its session.
  /// Null, with nothing changed, once the addition is over at its turn:
  /// another account is active, or [stillAdding] says so.
  ///
  /// Parked first, so a park that fails leaves the addition open, and the
  /// sign-out, of an account no longer active, hands over to no other. One
  /// that failed after the park goes on from there when it is asked again.
  Future<PrimarySwitchResult?> cancelAddition(
    String accountId, {
    required String backTo,
    required bool Function() stillAdding,
  }) => _afterLastSwitch(
    () => _cancelAddition(accountId, backTo: backTo, stillAdding: stillAdding),
  );

  Future<PrimarySwitchResult?> _cancelAddition(
    String accountId, {
    required String backTo,
    required bool Function() stillAdding,
  }) async {
    if (!stillAdding()) return null;
    final storage = _ref.read(optimizedStorageServiceProvider);
    final active = await storage.getEffectiveActiveServerId();
    final marked = _ref.read(addedAccountProvider);
    if (active != null || marked != (id: accountId, putAway: true)) {
      try {
        if (!await _ref
            .read(authStateManagerProvider.notifier)
            .parkActiveAccount(only: accountId)) {
          return null;
        }
      } catch (_) {
        // It can fail after the account is put away, closing its database.
        if (await _isActiveOpenWebUi(accountId)) rethrow;
      }
      _ref.read(addedAccountProvider.notifier).set(accountId, putAway: true);
    }
    // Asked once it is put away, when no sign-in reaches it any more.
    if (!await _signedInOnce(accountId)) {
      await _ref
          .read(openWebUiAccountsControllerProvider)
          .signOut(accountId, force: true);
    }
    _ref.read(addedAccountProvider.notifier).clear();
    // Signed out of meanwhile, there is none to go back to: whoever has the
    // chats keeps them.
    final back = await _useLibreChat(backTo, force: true);
    return back == PrimarySwitchResult.unknownAccount
        ? PrimarySwitchResult.done
        : back;
  }

  Future<bool> _signedInOnce(String accountId) async {
    final storage = _ref.read(optimizedStorageServiceProvider);
    final registry = await storage.getOpenWebUiRegistryStrict();
    return registry.account(accountId)?.userId != null ||
        (await storage.accountIdsWithSession()).contains(accountId);
  }

  Future<bool> _isActiveOpenWebUi(String accountId) async =>
      await _ref
          .read(optimizedStorageServiceProvider)
          .getEffectiveActiveServerId() ==
      accountId;

  Future<PrimarySwitchResult> _useLibreChat(
    String accountId, {
    required bool force,
    String? leaving,
    void Function()? endAddition,
    Future<bool> Function()? mayLeave,
    bool Function()? stillFrom,
    bool Function()? stillCurrent,
  }) async {
    bool current() => stillCurrent?.call() ?? true;
    void requireCurrent() {
      if (!(stillFrom?.call() ?? true) || !current()) {
        throw const AccountChangeSuperseded();
      }
    }

    final registry = await _ref.read(libreChatRegistryProvider.future);
    if (registry.byId(accountId) == null) {
      return PrimarySwitchResult.unknownAccount;
    }
    requireCurrent();
    final to = PrimaryAccountRef(PrimaryAccountKind.libreChat, accountId);
    if (mayLeave != null && _ref.read(primaryAccountProvider) != to) {
      if (!await mayLeave()) return PrimarySwitchResult.blockedByActiveReply;
      requireCurrent();
    }
    final from = _ref.read(primaryAccountProvider);
    if (!force &&
        from != to &&
        _ref.read(accountSwitchAsksProvider)()) {
      return PrimarySwitchResult.blockedByActiveReply;
    }
    // Before anything is written, so one that fails changes nothing.
    final left = leaving != null &&
        from.kind == PrimaryAccountKind.libreChat &&
        await _ref
            .read(authStateManagerProvider.notifier)
            .parkActiveAccount(only: leaving);
    if (left) _ref.invalidate(openWebUiAccountsProvider);
    if (from == to && (!left || current())) {
      if (left) endAddition?.call();
      return PrimarySwitchResult.done;
    }
    // What each step changed, captured exactly before anything is written,
    // for a step superseded after it: everything goes back to the value it
    // had (the saved backend choice as stored, Direct, Hermes or none
    // included; the active LibreChat account; the Open WebUI account it
    // parked), in reverse, and nothing of the switch stays.
    final previousBackend = PreferencesStore.getString(
      PreferenceKeys.preferredBackend,
    );
    final previousActive = registry.activeId;
    String? parkedId = left ? leaving : null;
    var activated = false;
    var preferred = false;
    Future<Never> superseded() async {
      if (preferred) await _restoreBackend(previousBackend);
      if (activated) {
        await _ref
            .read(libreChatRegistryProvider.notifier)
            .setActive(previousActive);
      }
      await _takeOpenWebUiBack(parkedId);
      await PrimarySwitchIntent.clear();
      throw const AccountChangeSuperseded();
    }

    if (!current()) await superseded();
    await _ref.read(keepWaitingMessagesProvider)();
    if (!current()) await superseded();
    await PrimarySwitchIntent(from: from, to: to).write();
    if (!current()) await superseded();
    _ref.read(accountChangeStopRepliesProvider)();
    _ref.read(endAccountCallsProvider)(AccountChange.chatsAccount);
    await _ref.read(replyStopsProvider).answered();
    // Parking [leaving] was this switch's own change, not another's.
    final overtaken = !left && !(stillFrom?.call() ?? true);
    if (overtaken || !current()) await superseded();
    if (from.kind == PrimaryAccountKind.openWebUi) {
      parkedId = await _parkOpenWebUi();
      if (!current()) await superseded();
    }
    await _ref.read(libreChatRegistryProvider.notifier).setActive(accountId);
    activated = true;
    if (!current()) await superseded();
    final registryNow = await _ref.read(libreChatRegistryProvider.future);
    if (registryNow.activeId != accountId) {
      // Signed out of while Open WebUI was parked for it: there is nothing
      // to put in charge. The account that was takes the tab back, Open
      // WebUI out of its park as a start-up recovery would take it.
      await _takeOpenWebUiBack(
        from.kind == PrimaryAccountKind.openWebUi ? from.id : parkedId,
      );
      await PrimarySwitchIntent.clear();
      return PrimarySwitchResult.unknownAccount;
    }
    if (!current()) await superseded();
    // The last write: a step superseded while it is made takes it back too.
    await _preferBackend(PreferredBackend.libreChat);
    preferred = true;
    if (!current()) await superseded();
    if (left) endAddition?.call();
    await PrimarySwitchIntent.clear();
    return PrimarySwitchResult.done;
  }

  /// Takes Open WebUI account [accountId], if any, out of the park a switch
  /// put it in, as a start-up recovery would.
  Future<void> _takeOpenWebUiBack(String? accountId) async {
    if (accountId == null) return;
    await _ref
        .read(openWebUiAccountsControllerProvider)
        .switchTo(accountId, force: true);
  }

  /// Makes Open WebUI account [accountId] the primary account, un-parking
  /// Open WebUI. Its saved session is taken up when it still has one.
  ///
  /// [stillFrom] and [mayLeave], as for [useLibreChat]: asked at the
  /// switch's turn, after the saved accounts are read and before anything
  /// changes; [stillFrom] again once the replies are stopped.
  Future<PrimarySwitchResult> useOpenWebUi(
    String accountId, {
    bool force = false,
    Future<bool> Function()? mayLeave,
    bool Function()? stillFrom,
  }) => _afterLastSwitch(
    () async => _primaryResult(
      await _pickOpenWebUi(
        accountId,
        force: force,
        mayLeave: mayLeave,
        stillFrom: stillFrom,
      ),
    ),
  );

  static PrimarySwitchResult _primaryResult(
    OpenWebUiAccountChangeResult? result,
  ) => switch (result) {
    null => PrimarySwitchResult.unknownAccount,
    OpenWebUiAccountChangeResult.blockedByActiveReply =>
      PrimarySwitchResult.blockedByActiveReply,
    _ => PrimarySwitchResult.done,
  };

  /// [useOpenWebUi], with how the account itself came into use. Throws
  /// [AccountNotSaved] for one not saved here. Every pick of an Open WebUI
  /// account goes through here, whoever has the chats as it is made: a switch
  /// asked for before it can still change that.
  Future<OpenWebUiAccountChangeResult> switchOpenWebUi(
    String accountId, {
    bool force = false,
    Future<bool> Function()? mayLeave,
    bool Function()? stillFrom,
  }) => _afterLastSwitch(
    () async =>
        await _pickOpenWebUi(
          accountId,
          force: force,
          mayLeave: mayLeave,
          stillFrom: stillFrom,
        ) ??
        (throw const AccountNotSaved()),
  );

  Future<OpenWebUiAccountChangeResult?> _pickOpenWebUi(
    String accountId, {
    required bool force,
    required Future<bool> Function()? mayLeave,
    required bool Function()? stillFrom,
  }) => endingDemo(
    _ref.container,
    () => _orSomebodyInCharge(
      PrimaryAccountRef(PrimaryAccountKind.openWebUi, accountId),
      () => _useOpenWebUi(
        accountId,
        force: force,
        mayLeave: mayLeave,
        stillFrom: stillFrom,
      ),
    ),
    took: (result) => _primaryResult(result) == PrimarySwitchResult.done,
  );

  Future<OpenWebUiAccountChangeResult?> _useOpenWebUi(
    String accountId, {
    required bool force,
    Future<bool> Function()? mayLeave,
    bool Function()? stillFrom,
  }) async {
    void requireFrom() {
      if (!(stillFrom?.call() ?? true)) {
        throw const AccountChangeSuperseded();
      }
    }

    requireFrom();
    final saved = await _ref
        .read(optimizedStorageServiceProvider)
        .getServerConfigsStrict();
    requireFrom();
    if (!saved.any((account) => account.id == accountId)) return null;
    if (mayLeave != null) {
      if (!await mayLeave()) {
        return OpenWebUiAccountChangeResult.blockedByActiveReply;
      }
      requireFrom();
    }
    final from = _ref.read(primaryAccountProvider);
    final to = PrimaryAccountRef(PrimaryAccountKind.openWebUi, accountId);
    if (from.kind == PrimaryAccountKind.openWebUi) {
      return _ref
          .read(openWebUiAccountsControllerProvider)
          .switchTo(accountId, force: force, stillFrom: stillFrom);
    }
    if (!force && _ref.read(accountSwitchAsksProvider)()) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    await _ref.read(keepWaitingMessagesProvider)();
    requireFrom();
    await PrimarySwitchIntent(from: from, to: to).write();
    _ref.read(accountChangeStopRepliesProvider)();
    _ref.read(endAccountCallsProvider)(AccountChange.chatsAccount);
    await _ref.read(replyStopsProvider).answered();
    try {
      requireFrom();
    } on AccountChangeSuperseded {
      await PrimarySwitchIntent.clear();
      rethrow;
    }
    // Open WebUI owns the tab before its account switch runs, so that
    // switch's own fallbacks see Open WebUI in charge.
    await _preferBackend(PreferredBackend.owui);
    final result = await _ref
        .read(openWebUiAccountsControllerProvider)
        .switchTo(accountId, force: true);
    await PrimarySwitchIntent.clear();
    return result;
  }

  /// Finishes or undoes a switch a previous run left unfinished, takes Open
  /// WebUI back when it was left parked with nothing in charge, and leaves an
  /// account whose sign-in the previous run ended in.
  Future<void> recoverAtStart() => _afterLastSwitch(_recoverAtStart);

  Future<void> _recoverAtStart() async {
    final intent = PrimarySwitchIntent.read();
    final storage = _ref.read(optimizedStorageServiceProvider);
    final registry = await _ref.read(libreChatRegistryProvider.future);
    final openWebUiAccounts = await storage.getServerConfigsStrict();
    // A switch to LibreChat makes its account active last, so a switch cut
    // short can be finished whenever its target account is still saved.
    final target = intent?.to;
    final libreChatUsable =
        target != null && target.kind == PrimaryAccountKind.libreChat
        ? target.id != null && registry.byId(target.id!) != null
        : registry.active != null;
    // Likewise a switch to an Open WebUI account it names, which must still
    // be saved; one that names none takes any.
    final openWebUiUsable =
        target != null &&
            target.kind == PrimaryAccountKind.openWebUi &&
            target.id != null
        ? openWebUiAccounts.any((account) => account.id == target.id)
        : openWebUiAccounts.isNotEmpty;
    final decision = decidePrimaryBootRecovery(
      intent: intent,
      preferredBackend: _ref.read(preferredBackendProvider),
      openWebUiParked: storage.isOpenWebUiParked,
      hasOpenWebUiAccounts: openWebUiUsable,
      hasActiveLibreChatAccount: libreChatUsable,
    );
    DebugLogger.info(
      'primary-boot-recovery',
      scope: 'accounts/primary',
      data: {'decision': decision.name},
    );
    switch (decision) {
      case PrimaryBootRecovery.none:
        return _leaveUnfinishedAddition(registry.activeId);
      case PrimaryBootRecovery.completeSwitch:
        await _complete(intent!.to, openWebUiAccounts);
      case PrimaryBootRecovery.revertSwitch:
        await _complete(intent!.from, openWebUiAccounts);
      case PrimaryBootRecovery.unparkOpenWebUi:
        final id = openWebUiAccounts.first.id;
        await _preferBackend(PreferredBackend.owui);
        await _ref
            .read(openWebUiAccountsControllerProvider)
            .switchTo(id, force: true);
    }
    await PrimarySwitchIntent.clear();
  }

  /// Leaves the active Open WebUI account as Cancel on its sign-in page does,
  /// where that was never finished: to LibreChat account [libreChat] if that has
  /// the chats, otherwise to an account that is signed in. Without one the
  /// sign-in goes on.
  Future<void> _leaveUnfinishedAddition(String? libreChat) async {
    if (!_activeWasNeverUsed(_ref)) return;
    final storage = _ref.read(optimizedStorageServiceProvider);
    final added = await storage.getEffectiveActiveServerId();
    if (added == null || added == _signingIn || await _signedInOnce(added)) {
      return;
    }
    if (_ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      if (libreChat == null) return;
      await _cancelAddition(
        added,
        backTo: libreChat,
        stillAdding: () => true,
      );
    } else if ((await storage.accountIdsWithSession()).isNotEmpty) {
      await _ref
          .read(openWebUiAccountsControllerProvider)
          .dropPendingAccount(added);
    }
  }

  /// Switches to [target]; an Open WebUI one no longer saved falls back to
  /// the first of [openWebUiAccounts].
  Future<void> _complete(
    PrimaryAccountRef target,
    List<ServerConfig> openWebUiAccounts,
  ) {
    final id = target.id;
    final openWebUiId = openWebUiAccounts.any((account) => account.id == id)
        ? id
        : openWebUiAccounts.firstOrNull?.id;
    return switch (target.kind) {
      PrimaryAccountKind.libreChat when id != null => _useLibreChat(
        id,
        force: true,
      ),
      PrimaryAccountKind.openWebUi when openWebUiId != null => _useOpenWebUi(
        openWebUiId,
        force: true,
      ).then(_primaryResult),
      _ => Future<PrimarySwitchResult>.value(PrimarySwitchResult.done),
    };
  }

  /// Makes [backend] the one in charge, and fails, changing nothing, when
  /// that does not reach disk: the switch's intent then stays for the next
  /// start to finish, rather than that start reading the old backend and
  /// undoing the switch.
  Future<void> _preferBackend(PreferredBackend backend) async {
    await PreferencesStore.putChecked(
      PreferenceKeys.preferredBackend,
      backend.name,
    );
    await _ref.read(preferredBackendProvider.notifier).set(backend);
  }

  /// The saved backend choice put back exactly as [raw] was stored (none at
  /// all when it was absent).
  Future<void> _restoreBackend(String? raw) async {
    await PreferencesStore.putChecked(PreferenceKeys.preferredBackend, raw);
    _ref.invalidate(preferredBackendProvider);
  }

  /// Parks the active Open WebUI account; returns its id, or null when this
  /// park put nothing away (no account active, or one already parked).
  Future<String?> _parkOpenWebUi() async {
    final storage = _ref.read(optimizedStorageServiceProvider);
    // Parked, no account reads as active, unless a park was cut short after
    // the flag was set, leaving the stored id naming one.
    final active = await storage.getEffectiveActiveServerId();
    if (active == null) return null;
    final wasParked = storage.isOpenWebUiParked;
    if (wasParked) {
      // That park had already filed the session away. Take it up first, so
      // parking again files it rather than the empty live slots over it.
      await storage.switchActiveServer(
        fromServerId: active,
        toServerId: active,
      );
    }
    await _ref.read(authStateManagerProvider.notifier).parkActiveAccount();
    return wasParked ? null : active;
  }
}
