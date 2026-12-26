import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:flutter_test/flutter_test.dart';

/// Leaves embeds as a cold start does, the saved servers unread, until the
/// returned function reads them: one, at `ai.internal.lan`, set to Always.
/// [takesRules] is false for a system whose web views take no rule; one that
/// does [fails] to set it.
void Function() holdEmbedsAsAtStart({
  bool takesRules = true,
  bool fails = false,
}) {
  final router = TailscaleRouter()
    ..updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    )
    ..setServerOverrides(const [], complete: false, heldBack: true);
  TailscaleWebViewGate.debugEmbedRule = (
    router: router,
    sync: WebViewProxySync<TailscaleRouter>(
      (_, _) async => takesRules && !fails,
    ),
    takes: Future.value(
      takesRules ? WebViewRules.someHosts : WebViewRules.none,
    ),
  );
  addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
  return () => router.setServerOverrides(const [
    (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
  ]);
}
