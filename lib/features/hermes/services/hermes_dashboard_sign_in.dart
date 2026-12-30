import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/current_localizations.dart';
import '../../../platform/tailscale_webview_proxy.dart';
import '../../../platform/webview_cookie_helper.dart';
import '../../../shared/services/navigation_service.dart';
import '../views/hermes_dashboard_auth_page.dart';
import 'hermes_dashboard_cookie_store.dart';

/// How a dashboard sign-in ended.
enum HermesDashboardSignInOutcome {
  signedIn,

  /// Closed first, or the dashboard did not say the user is signed in.
  notSignedIn,

  /// Not opened, or stopped on the way: a web view rule that its server, or
  /// one it went on to, needs is not in force.
  notCovered,

  /// As [notCovered], since the saved servers could not be read.
  serversUnread,

  /// Not opened: what an earlier sign-in left could not be cleared.
  notCleared,
}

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
  /// Flutter page, which shows its own failures.
  Future<HermesDashboardSignInOutcome> signIn(HermesConfig config) async {
    const notSignedIn = HermesDashboardSignInOutcome.notSignedIn;
    final bridge = NativeSheetBridge.instance;
    if (bridge.settingsSheetOpen) {
      if (config.accessHeaders.isEmpty) return _signInOverSheet(bridge, config);
      // The sheet's web view cannot add access headers; the Flutter page
      // can. Settings closes first, as for any Flutter page, and has gone
      // before the page opens, so the page is not opened under it.
      if (!await bridge.dismissSettings()) {
        if (!bridge.settingsLeaving) return notSignedIn;
        await bridge.untilSettingsClosed();
      }
    }
    final context = NavigationService.context;
    if (context == null || !context.mounted) return notSignedIn;
    return await HermesDashboardAuthPage.open(context, config)
        ? HermesDashboardSignInOutcome.signedIn
        : notSignedIn;
  }

  /// The sheet's web view takes the app's web view rule
  /// ([TailscaleWebViewGate]): it opens only once the rule covers this
  /// server, and not at all when a rule it needs is not in force, which
  /// the sign-in answers for Settings to say. A page it goes on to is asked
  /// about too; its frames, which the sheet does not tell, are not. The
  /// sheet's words for a failed load are set before it opens, so a page kept
  /// out by an unread saved-server list is not left to fail there.
  Future<HermesDashboardSignInOutcome> _signInOverSheet(
    NativeSheetBridge bridge,
    HermesConfig config,
  ) async {
    if (!await WebViewCookieHelper.clearOwedToEverybody()) {
      return HermesDashboardSignInOutcome.notCleared;
    }
    final gate = TailscaleWebViewGate(config.baseUrl, config.tailscaleRouting);
    var covered = true;
    var unread = false;
    try {
      if (await _presentOverSheet(
        bridge,
        config,
        () async {
          covered = await gate.ready();
          unread = gate.serversUnread();
          return covered = covered && !unread;
        },
        (url, allowed) async {
          // Asked again before the sheet has gone: why it stopped stays.
          if (!covered) return true;
          final stopped = await gate.stopsAddress(url);
          // So does the reason of one asked at the same time.
          if (!covered) return true;
          // Back on the dashboard meanwhile, it is refused, and ends nothing.
          if (!allowed()) return false;
          unread = gate.serversUnread(stopped: url);
          if (stopped || unread) covered = false;
          return !covered;
        },
      )) {
        return HermesDashboardSignInOutcome.signedIn;
      }
      if (covered) return HermesDashboardSignInOutcome.notSignedIn;
      return unread
          ? HermesDashboardSignInOutcome.serversUnread
          : HermesDashboardSignInOutcome.notCovered;
    } finally {
      gate.dispose();
    }
  }

  Future<bool> _presentOverSheet(
    NativeSheetBridge bridge,
    HermesConfig config,
    Future<bool> Function() mayLoad,
    Future<bool> Function(Uri url, bool Function() allowed) stops,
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
    ({bool allowed, bool leftDashboard, bool returnedToDashboard}) transitionTo(
      Uri target,
    ) => hermesDashboardNavigationTransition(
      target: target,
      dashboardRoot: root,
      leftDashboard: leftDashboard,
      returnedToDashboard: returnedToDashboard,
    );
    final l10n = currentAppLocalizations();
    final signedIn = await bridge.presentWebSignIn(
      mayLoad: mayLoad,
      title: l10n.hermesDashboardSignInTitle,
      cancelLabel: l10n.cancel,
      reloadLabel: l10n.retry,
      url: hermesDashboardLoginUrl(root).toString(),
      pageScript: () =>
          tailscalePageScripts(root).map((script) => script.source).join('\n'),
      checkScript: kHermesDashboardSignInCheckScript,
      checkUrl: hermesDashboardAuthCheckUrl(root).toString(),
      loadFailedMessage: l10n.hermesDashboardSignInLoadFailed,
      allowsNavigation: (url) async {
        final target = Uri.tryParse(url);
        if (target == null) return false;
        // A link the dashboard's rule refuses anyway does not end the sign-in.
        bool allowed() => transitionTo(target).allowed;
        if (!allowed()) return false;
        if (await stops(target, allowed)) return null;
        final transition = transitionTo(target);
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
