import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';

class SplashLauncherPage extends StatefulWidget {
  const SplashLauncherPage({super.key});

  @override
  State<SplashLauncherPage> createState() => _SplashLauncherPageState();
}

class _SplashLauncherPageState extends State<SplashLauncherPage> {
  bool _didPrecacheMarks = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_didPrecacheMarks) return;
    _didPrecacheMarks = true;
    // Only precache onboarding marks when no backend has been chosen yet;
    // returning users route straight past the backend chooser.
    final hasConfiguredBackend =
        PreferencesStore.isReady &&
        ((PreferencesStore.getString(PreferenceKeys.activeServerId)
                    ?.isNotEmpty ??
                false) ||
            (PreferencesStore.getString(PreferenceKeys.preferredBackend)
                    ?.isNotEmpty ??
                false));
    if (hasConfiguredBackend) return;
    precacheImage(const AssetImage('assets/icons/open_webui.png'), context);
    precacheImage(const AssetImage('assets/icons/hermes_agent.png'), context);
  }

  @override
  Widget build(BuildContext context) {
    return AdaptiveRouteShell(
      body: Center(
        child: SizedBox(
          width: 28,
          height: 28,
          child: AdaptiveProgressIndicator(
            strokeWidth: 2.5,
            color: context.conduitTheme.loadingIndicator,
          ),
        ),
      ),
    );
  }
}
