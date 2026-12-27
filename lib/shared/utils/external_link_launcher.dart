import 'package:conduit_core/network/external_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:conduit_core/utils/debug_logger.dart';

/// Re-exported: the allowlist moved into the core so every front-end
/// applies the same rule, and this file keeps the launching.
export 'package:conduit_core/network/external_link.dart';

LaunchMode defaultLaunchModeForAllowedExternalLink(Uri uri) {
  return switch (uri.scheme.toLowerCase()) {
    'http' || 'https' => LaunchMode.inAppBrowserView,
    _ => LaunchMode.externalApplication,
  };
}

/// The in-app browser opened last on iOS.
ChromeSafariBrowser? _inAppBrowser;

/// Closes the in-app browser on iOS, whichever opened it, for what opens in
/// the app under it. Android's gives way by itself: a link brings the app's
/// one activity forward, and what lay over it goes.
Future<void> closeInAppBrowser() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
  final browser = _inAppBrowser;
  _inAppBrowser = null;
  try {
    if (browser?.isOpened() ?? false) await browser!.close();
    await closeInAppWebView();
  } catch (error) {
    DebugLogger.log(
      'Unable to close the in-app browser: ${error.runtimeType}',
      scope: 'links',
    );
  }
}

/// Launches [url] if its scheme is allowlisted.
///
/// Web links open in the platform in-app browser by default
/// (SFSafariViewController on iOS, Custom Tabs on Android). Non-web schemes
/// such as `mailto:` still hand off to the OS.
///
/// Returns true when the launch was attempted, false when the URL was
/// rejected or launching failed. Never throws.
Future<bool> launchExternalLink(
  String url, {
  String scope = 'links',
  LaunchMode? mode,
  BrowserConfiguration browserConfiguration = const BrowserConfiguration(
    showTitle: true,
  ),
}) async {
  final uri = parseAllowedExternalLink(url);
  if (uri == null) {
    DebugLogger.log(
      'Blocked external link with disallowed scheme',
      scope: scope,
    );
    return false;
  }
  final launchMode = mode ?? defaultLaunchModeForAllowedExternalLink(uri);
  ChromeSafariBrowser? browser;
  try {
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        launchMode == LaunchMode.inAppBrowserView &&
        (uri.scheme == 'http' || uri.scheme == 'https')) {
      browser = _inAppBrowser = ChromeSafariBrowser();
      await browser.open(
        url: WebUri.uri(uri),
        settings: ChromeSafariBrowserSettings(
          presentationStyle: ModalPresentationStyle.OVER_FULL_SCREEN,
          transitionStyle: ModalTransitionStyle.COVER_VERTICAL,
          dismissButtonStyle: DismissButtonStyle.CLOSE,
          barCollapsingEnabled: true,
        ),
      );
      return true;
    }
    return await launchUrl(
      uri,
      mode: launchMode,
      browserConfiguration: browserConfiguration,
    );
  } catch (err) {
    browser?.dispose();
    DebugLogger.log('Unable to open url: $err', scope: scope);
    return false;
  }
}

/// Opens allowlisted web URLs in the platform in-app browser and hands other
/// allowlisted schemes, such as `mailto:`, to the OS.
Future<bool> launchInAppBrowserLink(String url, {String scope = 'links'}) {
  return launchExternalLink(
    url,
    scope: scope,
    browserConfiguration: const BrowserConfiguration(showTitle: true),
  );
}
