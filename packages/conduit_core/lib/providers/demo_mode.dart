import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show HermesBackendMode, HermesDesktopAuthKind;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show demoIsOn, reviewerModeProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PreferredBackend;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show OpenWebUiAccountChangeResult, accountAdditionOriginProvider;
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

/// The demo is switched on, or off for good.
Future<void> switchDemo(ProviderContainer container, {required bool on}) {
  _wentTo[container] = null;
  return container.read(reviewerModeProvider.notifier).setEnabled(on);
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
  await container.read(reviewerModeProvider.notifier).setEnabled(false);
}

/// Account [id] is removed: the demo is back if it was added from there and never
/// signed in.
Future<void> backToDemoWithout(ProviderContainer container, String id) async {
  if (_added[container] != id) return;
  _added[container] = null;
  await switchDemo(container, on: true);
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
      await switchDemo(container, on: true);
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
  // Back to the account that was there before the demo, if there was one.
  final left = container.read(accountAdditionOriginProvider) != null
      ? await accounts.abandonPendingSignIn()
      : await accounts.signOutOfOpenWebUi(added, force: true) !=
            OpenWebUiAccountChangeResult.blockedByActiveReply;
  if (left) await backToDemoWithout(container, added);
  return left;
}

/// A connection that needs no account can be used now. The demo ends for it, and an
/// account that was there before the demo keeps the chats: the connection joins it.
Future<void> endDemoForConnection(
  ProviderContainer container,
  PreferredBackend usable,
) => endDemo(
  container,
  usable: container.read(primaryAccountProvider).id == null ? usable : null,
);

/// An account signed in.
void noWayBackToDemo(ProviderContainer container) => _added[container] = null;

/// Ends the demo for a Hermes connection in use that can answer: not before its
/// sign-in. [hasSession] says whether one with a dashboard has had it. It has the
/// chats then or, where it [joins], as [endDemoForConnection] says.
Future<void> endDemoForHermes(
  ProviderContainer container, {
  bool Function(String baseUrl)? hasSession,
  bool joins = false,
}) async {
  final config = container.read(hermesConfigProvider);
  if (!config.isUsable || config.awaitsSignIn) return;
  if (config.mode == HermesBackendMode.desktopGateway &&
      config.desktopAuthKind == HermesDesktopAuthKind.dashboardCookie &&
      !(hasSession?.call(config.baseUrl) ?? false)) {
    return;
  }
  await (joins
      ? endDemoForConnection(container, PreferredBackend.hermes)
      : endDemo(container, usable: PreferredBackend.hermes));
}
