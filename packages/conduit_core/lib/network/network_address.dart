import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';

/// A server's address as [typed], an international name in it written as
/// name lookups need it: `bücher.example` as `xn--bcher-kva.example`. `Uri`
/// writes percent-escapes, which no lookup finds. [saved], the address a form
/// was filled with, stays: editing something else must not move a server.
String networkAddress(String typed, {String? saved}) {
  if (typed == saved || !typed.contains(_beyondAscii)) return typed;
  final uri = Uri.tryParse(typed);
  if (uri == null) return typed;
  final host = networkHost(uri.host);
  return host == uri.host ? typed : uri.replace(host: host).toString();
}

/// [host], as `Uri.host` gives it, in that form. Unchanged when a browser
/// would fold or compose one of its letters (full-width ones, an ideographic
/// full stop, an accent typed on its own): that names another server.
String networkHost(String host) {
  if (!host.contains('%')) return host;
  final String name;
  try {
    name = Uri.decodeComponent(host);
  } on FormatException {
    return host;
  }
  if (!_readAlike.hasMatch(name)) return host;
  final key = tailscaleHostKey(name);
  // The key drops final dots, which can name another virtual host.
  return key.contains('%') ? host : '$key${_finalDots.stringMatch(name)}';
}

/// Whether [a] and [b], as `Uri.host` gives them, name one host.
bool sameNetworkHost(String a, String b) =>
    networkHost(a).toLowerCase() == networkHost(b).toLowerCase();

/// [uri] with its host in that form, as a browser and the server itself write
/// it: for what one of them is told, or finds by it.
Uri networkUri(Uri uri) {
  final host = networkHost(uri.host);
  return host == uri.host ? uri : uri.replace(host: host);
}

/// Whether [a] and [b] are web addresses of one server: the same scheme, host
/// and port, the host in either of its two spellings ([sameNetworkHost]). What
/// goes by this may carry a credential, so no name that only looks alike counts.
bool sameServerOrigin(Uri a, Uri b) =>
    (a.isScheme('http') || a.isScheme('https')) &&
    a.isScheme(b.scheme) &&
    a.host.isNotEmpty &&
    sameNetworkHost(a.host, b.host) &&
    a.port == b.port;

/// Whether the origins [a] and [b] (`scheme://host:port`) are one server's.
/// An international name counts the same as typed and in the form lookups
/// need. To compare only: a stored origin, or what is found by one, keeps the
/// form it was saved in.
bool sameNetworkOrigin(String? a, String? b) => _lookupOrigin(a) == _lookupOrigin(b);

String? _lookupOrigin(String? origin) {
  if (origin == null || !origin.contains('%')) return origin;
  final uri = Uri.tryParse(origin);
  if (uri == null) return origin;
  return '${uri.scheme}://${networkHost(uri.host)}:${uri.port}';
}

final RegExp _beyondAscii = RegExp(r'[^\x00-\x7f]');
final RegExp _finalDots = RegExp(r'\.*$');

/// The letters of common scripts that Unicode's compatibility folding and
/// composition (NFKC) leave alone once lowercased, and a name's ASCII.
final RegExp _readAlike = RegExp(
  r'^[-.0-9A-Z_a-z'
  // Latin
  r'\u00c0-\u00d6\u00d8-\u00f6\u00f8-\u012f\u0131\u0134-\u013e\u0141-\u0148'
  r'\u014a-\u017e\u0218-\u021b\u1e00-\u1e99\u1e9e-\u1eff'
  // Greek, Cyrillic, Hebrew, Arabic
  r'\u0386\u0388-\u03a1\u03a3-\u03ce\u0400-\u0481\u0483-\u052f\u05d0-\u05ea'
  r'\u0620-\u0652\u0656-\u0669\u066e-\u0674\u0679-\u06d3'
  // Devanagari, Thai
  r'\u0900-\u093b\u093d-\u0957\u0960-\u0963\u0966-\u096f\u0971-\u097f'
  r'\u0e01-\u0e32\u0e34-\u0e3a\u0e40-\u0e4e'
  // Japanese, Chinese, Korean
  r'\u3041-\u3096\u309d\u309e\u30a1-\u30fa\u30fc-\u30fe'
  r'\u3400-\u4dbf\u4e00-\u9ffc\uac00-\ud7a3]*$',
);
