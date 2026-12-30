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

/// Ends the demo, which has no server and is what shows for as long as it is on;
/// whether it was. [usable], a connection that needs no account, has the chats
/// then.
Future<bool> endDemo(
  ProviderContainer container, {
  PreferredBackend? usable,
}) async {
  if (!container.read(reviewerModeProvider)) return false;
  if (usable != null) {
    await container.read(primaryAccountSwitcherProvider).chooseBackend(usable);
  }
  await container.read(reviewerModeProvider.notifier).setEnabled(false);
  return true;
}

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
