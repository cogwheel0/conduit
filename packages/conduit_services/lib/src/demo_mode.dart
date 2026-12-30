import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show HermesBackendMode, HermesDesktopAuthKind;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show reviewerModeProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PreferredBackend;
import 'package:conduit_core/providers/primary_account_switcher.dart'
    show primaryAccountSwitcherProvider;
import 'package:riverpod/riverpod.dart' show ProviderContainer;

/// The Open WebUI account added from the demo, until it signs in or something else
/// has the chats: given up, it leads back there.
final _added = Expando<String>();

/// Whether the demo ended for something that has the chats now.
final _goesOn = Expando<bool>();

/// Whether the words left in the demo's New Chat are for what has the chats now:
/// [account], or none. One that was added and is given up leads back to the demo.
bool demoWentOn(ProviderContainer container, String? account) {
  final added = _added[container];
  return (_goesOn[container] ?? false) && (added == null || added == account);
}

/// The demo is switched on, or off for good.
Future<void> switchDemo(ProviderContainer container, {required bool on}) {
  _goesOn[container] = false;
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
  _added[container] = null;
  if (!container.read(reviewerModeProvider)) return;
  if (usable != null) {
    await container.read(primaryAccountSwitcherProvider).chooseBackend(usable);
  }
  _added[container] = added;
  _goesOn[container] = true;
  await container.read(reviewerModeProvider.notifier).setEnabled(false);
}

/// Account [id] is removed: the demo is back if it was added from there and never
/// signed in.
Future<void> backToDemoWithout(ProviderContainer container, String id) async {
  if (_added[container] != id) return;
  _added[container] = null;
  await switchDemo(container, on: true);
}

/// An account signed in.
void noWayBackToDemo(ProviderContainer container) => _added[container] = null;

/// Ends the demo for a Hermes connection in use that can answer: not before its
/// sign-in. [hasSession] says whether one with a dashboard has had it.
Future<void> endDemoForHermes(
  ProviderContainer container, {
  bool Function(String baseUrl)? hasSession,
}) async {
  final config = container.read(hermesConfigProvider);
  if (!config.isUsable || config.awaitsSignIn) return;
  if (config.mode == HermesBackendMode.desktopGateway &&
      config.desktopAuthKind == HermesDesktopAuthKind.dashboardCookie &&
      !(hasSession?.call(config.baseUrl) ?? false)) {
    return;
  }
  await endDemo(container, usable: PreferredBackend.hermes);
}
