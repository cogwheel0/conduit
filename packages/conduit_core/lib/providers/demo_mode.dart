import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show HermesBackendMode, HermesDesktopAuthKind;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show
        demoIsOn,
        demoRunProvider,
        reviewerModeProvider,
        selectedModelProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PreferredBackend, preferredBackendProvider;
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart'
    show accountlessPrimaryBackendUsableProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountAdditionOriginProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart'
    show primaryAccountSwitcherProvider;
import 'package:riverpod/riverpod.dart' show ProviderContainer;

/// The Open WebUI account added from the demo, until it signs in or something else
/// has the chats: given up, it leads back there.
final _added = Expando<String>();

/// What the demo ended for: an account added from there, or something else that had
/// the chats at once. Null while it is on, and once it was only switched off.
typedef DemoWentTo = ({String? account});

final _wentTo = Expando<DemoWentTo>();

/// Whom the words left in the demo's New Chat are for.
DemoWentTo? demoWentTo(ProviderContainer container) => _wentTo[container];

/// Switches the demo. No model is both its and an account's, and the list of the other
/// side can take a while: until then none is selected.
Future<void> _switch(ProviderContainer container, {required bool on}) {
  final changes = container.read(reviewerModeProvider) != on;
  final switched = container.read(reviewerModeProvider.notifier).setEnabled(on);
  if (changes) container.read(selectedModelProvider.notifier).clear();
  return switched;
}

/// The demo is switched on, or off for good.
Future<void> switchDemo(ProviderContainer container, {required bool on}) {
  // One that ended for whatever has the chats now is over as well. While an account
  // added from there has not signed in, it is still the same one.
  final another =
      !container.read(reviewerModeProvider) &&
      _wentTo[container] != null &&
      _added[container] == null;
  if (!on || another) container.read(demoRunProvider.notifier).over();
  return _back(container, on: on);
}

/// As [switchDemo], but switched on it is the demo that was left.
Future<void> _back(ProviderContainer container, {bool on = true}) {
  _wentTo[container] = null;
  return _switch(container, on: on);
}

/// Ends the demo, which has no server and is what shows for as long as it is on:
/// for the account [added], or for good. [usable], a connection that needs no
/// account, has the chats then.
Future<void> endDemo(
  ProviderContainer container, {
  PreferredBackend? usable,
  String? added,
}) async {
  // It ended for this one already.
  if (_added[container] != added) _added[container] = null;
  if (!container.read(reviewerModeProvider)) return;
  if (usable != null) {
    await container.read(primaryAccountSwitcherProvider).chooseBackend(usable);
  }
  _added[container] = added;
  _wentTo[container] = (account: added);
  await _switch(container, on: false);
}

/// Account [id] is removed: the demo is back if it was added from there and never
/// signed in.
Future<void> backToDemoWithout(ProviderContainer container, String id) async {
  if (_added[container] != id) return;
  _added[container] = null;
  await _back(container);
}

/// Runs [change], by which an account comes to have the chats, outside the demo,
/// which reaches no server. The demo is back where the change was refused, or none
/// [took] them. [added], as for [endDemo].
Future<T> endingDemo<T>(
  ProviderContainer container,
  Future<T> Function() change, {
  required bool Function(T result) took,
  String? added,
}) async {
  if (!demoIsOn(container.read)) return change();
  await endDemo(container, added: added);
  var over = false;
  try {
    final result = await change();
    over = took(result);
    return result;
  } finally {
    if (!over) {
      _added[container] = null;
      await _back(container);
    }
  }
}

/// The account added from the demo that has not signed in yet.
String? addedFromDemo(ProviderContainer container) => _added[container];

/// Gives up the account added from the demo: it is removed, and the demo is back.
/// False where it stays, or there is none.
Future<bool> giveUpForDemo(ProviderContainer container) async {
  final added = _added[container];
  if (added == null) return false;
  final accounts = container.read(primaryAccountSwitcherProvider);
  final addition = container.read(accountAdditionOriginProvider.notifier);
  final endAddition = addition.endLater();
  // Back to the account that was there before the demo, if one is signed in.
  var left =
      container.read(accountAdditionOriginProvider) != null &&
      await accounts.abandonPendingSignIn();
  // The demo needs none: beside signed-out ones it is removed all the same.
  if (!left && await accounts.dropPendingOpenWebUi(added)) {
    left = true;
    endAddition();
  }
  if (left) await backToDemoWithout(container, added);
  return left;
}

/// A connection that needs no account can be used now. The demo ends for it, and
/// whoever had the chats before the demo keeps them, an account or a connection of
/// another kind: this one joins. What a new one does beside them outside the demo is
/// its page's to do afterwards: a Direct one takes the chats from a Hermes that is
/// alone, which hides them.
Future<void> endDemoForConnection(
  ProviderContainer container,
  PreferredBackend usable,
) async {
  if (!demoIsOn(container.read)) return endDemo(container);
  final taken =
      container.read(primaryAccountProvider).id != null ||
      await _connectionHasChats(container);
  await endDemo(container, usable: taken ? null : usable);
}

/// Whether the chats are a Direct connection's or Hermes's. Not known counts as
/// yes: nothing is taken from them.
Future<bool> _connectionHasChats(ProviderContainer container) async {
  switch (container.read(preferredBackendProvider)) {
    case PreferredBackend.hermes:
      return container.read(hermesConfigProvider).isUsable;
    case PreferredBackend.direct:
      try {
        final profiles = await container.read(
          directConnectionProfilesProvider.future,
        );
        return profiles.any((profile) => profile.isUsable) ||
            container.read(accountlessPrimaryBackendUsableProvider);
      } catch (_) {
        return true;
      }
    case PreferredBackend.unset:
    case PreferredBackend.owui:
    case PreferredBackend.libreChat:
      return false;
  }
}

/// An account signed in.
void noWayBackToDemo(ProviderContainer container) => _added[container] = null;

/// Ends the demo for a Hermes connection in use that can answer: not before its
/// sign-in. [hasSession] says whether one with a dashboard has had it. One [picked]
/// by hand ends it at once: its chats ask for a sign-in it still needs. It has the
/// chats then or, where it [joins], as [endDemoForConnection] says.
Future<void> endDemoForHermes(
  ProviderContainer container, {
  bool Function(String baseUrl)? hasSession,
  bool picked = false,
  bool joins = false,
}) async {
  final config = container.read(hermesConfigProvider);
  if (!config.isUsable || config.awaitsSignIn && !picked) return;
  if (!picked &&
      config.mode == HermesBackendMode.desktopGateway &&
      config.desktopAuthKind == HermesDesktopAuthKind.dashboardCookie &&
      !(hasSession?.call(config.baseUrl) ?? false)) {
    return;
  }
  await (joins
      ? endDemoForConnection(container, PreferredBackend.hermes)
      : endDemo(container, usable: PreferredBackend.hermes));
}
