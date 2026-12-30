import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_opening.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hermes_dashboard_sign_in.dart';

/// The gateway behind [service] when the person signs in to it, by the browser
/// or on its dashboard's page, and can do so again. A session token is no
/// sign-in: it is typed in Settings.
HermesDesktopApiService? hermesToSignInTo(HermesBackendService? service) =>
    service is HermesDesktopApiService &&
        service.config.desktopAuthKind != HermesDesktopAuthKind.legacyToken
    ? service
    : null;

/// Signs in to [gateway] again, the way its connection was set up with, and reads
/// what its ended sign-in kept away. False when that was closed or failed.
Future<bool> signInToHermesAgain(
  ProviderContainer container,
  HermesDesktopApiService gateway,
) async {
  final signedIn = switch (gateway.config.desktopAuthKind) {
    HermesDesktopAuthKind.dashboardCookie =>
      await container
              .read(hermesDashboardSignInProvider)
              .signIn(gateway.config) ==
          HermesDashboardSignInOutcome.signedIn,
    _ => await gateway.signInNative() != null,
  };
  if (!signedIn) return false;
  container.invalidate(hermesDesktopModelsProvider);
  readFailedHermesListsAgain(container);
  container.read(hermesChatOpeningProvider.notifier).signedIn();
  return true;
}
