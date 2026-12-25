/// Keeps web pages of a server set to always use Tailscale off WebRTC.
library;

import 'dart:convert';

import '../../web_embed/web_embed_document.dart'
    show webEmbedBlockedNetworkScript;
import 'tailscale_host_key.dart';
import 'tailscale_router.dart';

/// The script for every frame of a web view, before the page's own scripts,
/// that takes WebRTC out of pages of a server set to Always. A web view's
/// Tailscale rule covers what a page loads, and not WebRTC, which would go out
/// on the ordinary network. Empty when no server is set to Always.
///
/// [page] is what the web view opens. Where that is such a server, every frame
/// is without WebRTC, whosever it is. Otherwise a frame goes by its address and
/// those above it, for a page that goes on to such a server later. The frames
/// in a sandboxed page see "null" for it, so there it may be such a server's.
/// Until the saved servers are read, any may be one. [alsoAlways]: servers not
/// saved yet.
String tailscalePageScript(
  TailscaleRouter router, {
  Uri? page,
  Iterable<String> alsoAlways = const [],
}) {
  final always = {...router.alwaysHosts, ...alsoAlways};
  if (router.webViewsHeldBack ||
      page != null && always.contains(tailscaleHostKey(page.host))) {
    return webEmbedBlockedNetworkScript;
  }
  if (always.isEmpty) return '';
  return '''
(() => {
  const always = ${jsonEncode([for (final key in always.toList()..sort()) ..._asWebViewsWrite(key)])};
  const hostOf = (address) => {
    try { return new URL(address).hostname; } catch (_) { return ''; }
  };
  const isAlways = (address) => always.includes(hostOf(address)
    .replace(/^\\[|\\]\$/g, '').replace(/\\.+\$/, ''));
  const above = [...(location.ancestorOrigins ?? [])];
  if (!above.includes('null') && ![location.href, ...above].some(isAlways)) {
    return;
  }
$webEmbedBlockedNetworkScript})();
''';
}

/// A host's [key] as a page's `URL` writes that host: an IPv4 address also as
/// an IPv6 one can hold it, which has one key with it here and stays apart
/// there.
List<String> _asWebViewsWrite(String key) {
  final bytes = tailscaleKeyAddressBytes(key);
  if (bytes == null || bytes.length != 4) return [key];
  String group(int at) => ((bytes[at] << 8) | bytes[at + 1]).toRadixString(16);
  return [key, '::ffff:${group(0)}:${group(2)}'];
}
