/// What a saved server is called where the person has to tell it from the
/// others they saved: the phones' lists and, over the protocol, the Mac's.
library;

import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/models/openwebui_registry.dart';

/// A saved server's name, or the host of its first route when it has none.
///
/// Connecting names a server after the host it reached. Once no route has
/// that host -- its address was edited or removed -- the name is that of an
/// address the server no longer has, and counts as none. Only a name that
/// looks like an address does ([_looksLikeAddress]): a word such as "lab" can
/// be one a person gave, and stays.
///
/// A host that one of the [others] saved goes by too says nothing: it gets the
/// port and path of the route it is from.
String serverDisplayName(
  OpenWebUiServer server, {
  Iterable<OpenWebUiServer> others = const [],
}) {
  final name = _plainName(server);
  final url = server.endpoints
      .map((endpoint) => endpoint.url)
      .where((url) => _hostOf(url) == name)
      .firstOrNull;
  if (url == null ||
      !others.any(
        (other) => other.id != server.id && _plainName(other) == name,
      )) {
    return name;
  }
  return serverAddressInFull(url);
}

String _plainName(OpenWebUiServer server) {
  final hosts = [
    for (final endpoint in server.endpoints) _hostOf(endpoint.url),
  ];
  final name = server.name.trim();
  if (name.isNotEmpty && (hosts.contains(name) || !_looksLikeAddress(name))) {
    return name;
  }
  return hosts.first.isEmpty ? server.endpoints.first.url : hosts.first;
}

/// Whether [server] goes by nothing friendlier than an address (an IP or a
/// host name), so a list draws a server symbol for it rather than initials
/// made of digits or letters of a domain.
bool serverIsKnownOnlyByAddress(OpenWebUiServer server) {
  final name = _plainName(server);
  return server.endpoints.any(
    (endpoint) => endpoint.url == name || _hostOf(endpoint.url) == name,
  );
}

/// What the LibreChat server of [account] is called: its own title, or its
/// host when it has none. Most servers keep the title "LibreChat", which counts
/// as none: it says no more than the kind, shown beside it. A title that another
/// server of the [accounts] has too gives way to the host as well, with port and
/// path when that is what another one is called or reached at.
String libreChatServerName(
  LibreChatAccount account, {
  Iterable<LibreChatAccount> accounts = const [],
}) {
  final others = accounts.where(
    (other) => other.server.baseUrl != account.server.baseUrl,
  );
  final title = _titleOf(account);
  if (title != null && !others.any((other) => _titleOf(other) == title)) {
    return title;
  }
  final host = account.host;
  return others.any((other) => other.host == host || _titleOf(other) == host)
      ? serverAddressInFull(account.server.baseUrl)
      : host;
}

String? _titleOf(LibreChatAccount account) {
  final title = account.serverTitle?.trim();
  return title == null || title.isEmpty || title.toLowerCase() == 'librechat'
      ? null
      : title;
}

String _hostOf(String url) => Uri.tryParse(url)?.host ?? '';

/// [url] without its scheme, as in an address: an IPv6 host in brackets. The
/// scheme's own port is said too, as another server may differ in nothing else,
/// and a path, which several can share one port by. One that can't be read stays
/// as it is.
String serverAddressInFull(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return '$host:${uri.port}${uri.path.replaceFirst(RegExp(r'/+$'), '')}';
}

/// Whether [name] can only be an address: a host as a URL's is written (lower
/// case, an IPv6 address without its brackets) with a dot or a colon in it.
bool _looksLikeAddress(String name) =>
    name.contains(RegExp('[.:]')) &&
    _hostOf('http://${name.contains(':') ? '[$name]' : name}') == name;
