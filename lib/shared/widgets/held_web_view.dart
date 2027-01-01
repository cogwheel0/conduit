import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/web_embed/page_scripts.dart'
    show pageScriptNoncesScript;
import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show webEmbedBlockedNetworkScript;
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Whether web views here are WebKit's, which take [heldContentBlockers].
bool get webViewTakesHostRules =>
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.macOS;

/// [webViewHostRulesWithoutPlainHttp] as the plugin takes them; none on Android,
/// whose web view has no such rules.
///
/// The plugin reads them before it loads a page given as `initialData`, and
/// loads none where they can't be set. A page loaded later may be there first.
/// A view with rules is built in a [HeldWebViewTurn].
List<ContentBlocker> heldContentBlockers({
  Iterable<String> hosts = const [],
  Iterable<String> frameHosts = const [],
}) => [
  if (webViewTakesHostRules)
    for (final rule in webViewHostRulesWithoutPlainHttp(
      hosts: hosts,
      frameHosts: frameHosts,
    ))
      _contentBlocker(rule),
];

/// The plugin asks each rule whether its address is case-sensitive; WebKit's own
/// answer is no.
ContentBlocker _contentBlocker(Map<String, Map<String, Object>> rule) =>
    ContentBlocker.fromMap({
      ...rule,
      'trigger': {'url-filter-is-case-sensitive': false, ...?rule['trigger']},
    });

/// What keeps plain http from a page that may use the network ([plainHttpRules]). A
/// web view has these or [heldContentBlockers], and is built and given its page as
/// with those, unless it is a sign-in's.
List<ContentBlocker> shutContentBlockers() => [
  if (webViewTakesHostRules)
    for (final rule in plainHttpRules()) _contentBlocker(rule),
];

/// The answer of a held page's own [address] to [request], for Android's web
/// view: [document], with a header that lets it and every frame in it connect
/// to nothing. Text given to the web view carries no headers. Null for any
/// other request, which the page's policy and the view's settings judge.
///
/// Chromium's web view knows the header from version 152 on
/// ([webViewHoldsPages]). An older one leaves it unread.
WebResourceResponse? heldPageAnswer(
  WebResourceRequest request, {
  required String address,
  required String document,
}) => request.isForMainFrame == true && request.url.rawValue == address
    ? WebResourceResponse(
        contentType: 'text/html',
        contentEncoding: 'utf-8',
        statusCode: 200,
        reasonPhrase: 'OK',
        headers: const {
          'Connection-Allowlist': '()',
          'Cache-Control': 'no-store',
        },
        data: utf8.encode(document),
      )
    : null;

const int _firstAndroidWebViewThatHolds = 152;

/// Whether the web view here keeps a held page from every host, before anybody
/// has opened it: Android's runs the app's script first and knows
/// [heldPageAnswer]'s header.
Future<bool> webViewHoldsPages() => _holdsPages ??= _readHoldsPages();

/// As [webViewHoldsPages], null until that is known.
bool? get webViewHoldsPagesNow =>
    defaultTargetPlatform == TargetPlatform.android ? _holdsPagesNow : true;

Future<bool>? _holdsPages;
bool? _holdsPagesNow;

@visibleForTesting
void debugForgetWebViewHoldsPages() {
  _holdsPages = null;
  _holdsPagesNow = null;
}

Future<bool> _readHoldsPages() async {
  if (defaultTargetPlatform != TargetPlatform.android) return true;
  try {
    final package = await InAppWebViewController.getCurrentWebViewPackage();
    final version = int.tryParse(package?.versionName?.split('.').first ?? '');
    return _holdsPagesNow =
        version != null &&
        version >= _firstAndroidWebViewThatHolds &&
        await WebViewFeature.isFeatureSupported(
          WebViewFeature.DOCUMENT_START_SCRIPT,
        );
  } catch (_) {
    return _holdsPagesNow = false;
  }
}

/// How long a view keeps its turn when it never says that its page loads.
const Duration heldWebViewTurnLimit = Duration(seconds: 2);

/// The views that are to be built, the one whose turn it is first.
final List<_HeldWebViewTurnState> _turns = [];
Timer? _turnLimit;

/// Builds web views with [heldContentBlockers] or [shutContentBlockers] one after
/// the other.
///
/// The plugin stores the rules of every view under one name. WebKit before
/// iOS 26 sets several lists at once, so that views built together could get
/// each other's rules, or an error and no page.
class HeldWebViewTurn extends StatefulWidget {
  const HeldWebViewTurn({super.key, this.onTurn, required this.builder});

  /// Called once, when the view is about to be built.
  final VoidCallback? onTurn;

  /// Builds the web view, which calls `loading` when its own page starts to
  /// load: its rules are set by then.
  final Widget Function(BuildContext context, VoidCallback loading) builder;

  @override
  State<HeldWebViewTurn> createState() => _HeldWebViewTurnState();
}

class _HeldWebViewTurnState extends State<HeldWebViewTurn> {
  bool _begun = false;

  @override
  void initState() {
    super.initState();
    if (!webViewTakesHostRules) {
      _begun = true;
      widget.onTurn?.call();
      return;
    }
    _turns.add(this);
    if (_turns.length == 1) _begin();
  }

  @override
  void dispose() {
    // Once begun, its rules may still be on their way to the store.
    if (!_begun) _turns.remove(this);
    super.dispose();
  }

  void _begin() {
    _begun = true;
    _turnLimit = Timer(heldWebViewTurnLimit, _end);
    widget.onTurn?.call();
  }

  void _end() {
    if (_turns.isEmpty || _turns.first != this) return;
    _turnLimit?.cancel();
    _turns.removeAt(0);
    if (_turns.isEmpty) return;
    final next = _turns.first;
    next.setState(next._begin);
  }

  @override
  Widget build(BuildContext context) =>
      _begun ? widget.builder(context, _end) : const SizedBox.expand();
}

/// Takes WebRTC out of every frame ([webEmbedBlockedNetworkScript]), and lets
/// the page's own scripts run ([pageScriptNoncesScript]). On Android it is
/// certain to come before the page's own scripts only with a web view
/// that has the document-start feature: a page is not shown without it.
UserScript heldNetworkScript() => UserScript(
  source: '$webEmbedBlockedNetworkScript\n$pageScriptNoncesScript',
  injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
  forMainFrameOnly: false,
  allowedOriginRules: const {'*'},
);

/// Keeps WebKit on an iPhone from zooming into a field with small type as it is
/// tapped: the page stays zoomed after that, with nothing to say how to go back.
/// A pinch zooms as before, with
/// [InAppWebViewSettings.ignoresViewportScaleLimits]. Android zooms into no field,
/// and would lose the pinch.
List<UserScript> fieldZoomScripts() => [
  if (defaultTargetPlatform == TargetPlatform.iOS)
    UserScript(
      source:
          "document.querySelectorAll('meta[name=viewport]').forEach("
          "(view) => { view.content += ', maximum-scale=1'; });",
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
      forMainFrameOnly: true,
      allowedOriginRules: const {'*'},
    ),
];

/// A JavaScript expression for a function that hands the app one message as
/// text, through the plugin's handler [handlerName] with [token]. What is sent
/// before the plugin is ready waits for it.
String nativeBridgeScript({
  required String handlerName,
  required String token,
}) =>
    '''
(() => {
  const name = ${jsonEncode(handlerName)};
  const token = ${jsonEncode(token)};
  const queue = [];
  const bridge = () => window.flutter_inappwebview;
  const ready = () => bridge() && typeof bridge().callHandler === 'function';
  window.addEventListener('flutterInAppWebViewPlatformReady', () => {
    while (queue.length) bridge().callHandler(name, token, queue.shift());
  }, { once: true });
  return (payload) => {
    if (ready()) bridge().callHandler(name, token, payload);
    else queue.push(payload);
  };
})()''';
