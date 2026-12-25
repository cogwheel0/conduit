import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show webEmbedBlockedNetworkScript;
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Whether web views here are WebKit's, which take [heldContentBlockers].
bool get webViewTakesHostRules =>
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.macOS;

/// [webViewHostRules] as the plugin takes them; none on Android, whose web
/// view has no such rules.
///
/// The plugin reads them before it loads a page given as `initialData`, and
/// loads none where they can't be set. A page loaded later may be there first.
List<ContentBlocker> heldContentBlockers({
  Iterable<String> hosts = const [],
  Iterable<String> frameHosts = const [],
}) => [
  if (webViewTakesHostRules)
    for (final rule in webViewHostRules(hosts: hosts, frameHosts: frameHosts))
      ContentBlocker.fromMap(rule),
];

/// Takes WebRTC out of every frame ([webEmbedBlockedNetworkScript]). On Android
/// it is certain to come before the page's own scripts only with a web view
/// that has the document-start feature: a page is not shown without it.
UserScript heldNetworkScript() => UserScript(
  source: webEmbedBlockedNetworkScript,
  injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
  forMainFrameOnly: false,
  allowedOriginRules: const {'*'},
);
