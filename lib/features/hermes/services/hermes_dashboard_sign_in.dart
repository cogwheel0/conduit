import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/current_localizations.dart';
import '../../../platform/tailscale_webview_proxy.dart';
import '../../../shared/services/navigation_service.dart';
import '../views/hermes_dashboard_auth_page.dart';
import 'hermes_dashboard_cookie_store.dart';

final hermesDashboardSignInProvider = Provider<HermesDashboardSignIn>(
  (ref) => const HermesDashboardSignIn(),
);

/// Signs in to a Hermes Desktop Gateway's dashboard, whose session lives in
/// the web view's cookies. Passwords and identity-provider credentials stay
/// inside the web view and are never read by Conduit.
class HermesDashboardSignIn {
  const HermesDashboardSignIn();

  /// Signs in to [config]'s dashboard. Over the native Settings sheet the
  /// sign-in opens in a web view of the sheet's own; elsewhere it is the
  /// Flutter page. Answers whether the dashboard says the user is signed in.
  Future<bool> signIn(HermesConfig config) async {
    final bridge = NativeSheetBridge.instance;
    if (bridge.settingsSheetOpen) {
      if (config.accessHeaders.isEmpty) return _signInOverSheet(bridge, config);
      // The sheet's web view cannot add access headers; the Flutter page
      // can. Settings closes first, as for any Flutter page, and has gone
      // before the page opens, so the page is not opened under it.
      if (!await bridge.dismissSettings()) {
        if (!bridge.settingsLeaving) return false;
        await bridge.untilSettingsClosed();
      }
    }
    final context = NavigationService.context;
    if (context == null || !context.mounted) return false;
    return HermesDashboardAuthPage.open(context, config);
  }

  /// The sheet's web view takes the app's web view rule
  /// ([TailscaleWebViewGate]): it opens only once the rule covers this
  /// server, and not at all when a rule it needs is not in force.
  Future<bool> _signInOverSheet(
    NativeSheetBridge bridge,
    HermesConfig config,
  ) async {
    final gate = TailscaleWebViewGate(config.baseUrl, config.tailscaleRouting);
    try {
      if (!await gate.ready()) return false;
      return await _presentOverSheet(bridge, config);
    } finally {
      gate.dispose();
    }
  }

  Future<bool> _presentOverSheet(
    NativeSheetBridge bridge,
    HermesConfig config,
  ) async {
    final root = hermesDashboardRoot(config.baseUrl);
    final origin = root.toString();
    final generation = HermesDashboardCookieStore.begin(origin);
    Set<String> baseline;
    try {
      baseline = await HermesDashboardCookieStore.snapshot(origin);
    } catch (_) {
      baseline = const {};
    }
    // The dashboard may send the user to an identity provider once; back on
    // the dashboard, it may not leave again.
    var leftDashboard = false;
    var returnedToDashboard = false;
    final l10n = currentAppLocalizations();
    final signedIn = await bridge.presentWebSignIn(
      title: l10n.hermesDashboardSignInTitle,
      cancelLabel: l10n.cancel,
      reloadLabel: l10n.retry,
      url: hermesDashboardLoginUrl(root).toString(),
      checkScript: kHermesDashboardSignInCheckScript,
      checkUrl: hermesDashboardAuthCheckUrl(root).toString(),
      loadFailedMessage: l10n.hermesDashboardSignInLoadFailed,
      allowsNavigation: (url) {
        final target = Uri.tryParse(url);
        if (target == null) return false;
        final transition = hermesDashboardNavigationTransition(
          target: target,
          dashboardRoot: root,
          leftDashboard: leftDashboard,
          returnedToDashboard: returnedToDashboard,
        );
        leftDashboard = transition.leftDashboard;
        returnedToDashboard = transition.returnedToDashboard;
        return transition.allowed;
      },
      checksPage: (url) => hermesDashboardShouldCheckSignIn(
        loaded: Uri.tryParse(url),
        root: root,
        checking: false,
      ),
    );
    if (!signedIn) return false;
    try {
      await HermesDashboardCookieStore.register(
        origin,
        generation: generation,
        baseline: baseline,
        retainedNames: kHermesDashboardRetainedCookieNames,
      );
    } catch (error) {
      // Unrecorded, the session's cookies would outlive Sign Out, which
      // deletes only those recorded: the sign-in does not count, as the
      // Flutter page has it.
      DebugLogger.warning(
        'dashboard-cookie-register-failed',
        scope: 'hermes/desktop/auth',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
    return true;
  }
}
