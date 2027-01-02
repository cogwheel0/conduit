import 'dart:math';

import 'package:clock/clock.dart';

import 'package:conduit_core/auth/oidc/oidc_pkce.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/models/openwebui_registry.dart'
    show isCapturedSessionHeader;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/network_address.dart';

/// Open WebUI 0.14.2's sign-in for an app through a web view: SSO, a
/// trusted header or a sign-in proxy, which no password form can do.
///
/// The app asks the server for a sign-in request
/// (`POST /api/v1/auths/sessions/requests`), shows the server's approval
/// page in a web view, and catches the page's last navigation: to
/// `http://127.0.0.1:<port>?code=…&state=…`, which nothing listens on. The
/// code and the PKCE verifier, which never left the app, are then exchanged
/// for a session this app renews (`POST /api/v1/auths/sessions/exchange`).
///
/// The core (or `conduitd` for the Mac) owns the request, its `state` and
/// its verifier. A web view only catches a URL and hands it back.

/// How long the server keeps a sign-in request (`routers/sessions.py`,
/// `authorization_request`): the request ends here at the same time.
const Duration openWebUiWebSignInLifetime = Duration(seconds: 600);

/// What a web view does with a navigation during a web sign-in
/// ([classifyWebSignInNavigation]).
enum WebSignInNavigation {
  /// The sign-in's callback: cancel it, and hand the URL to the core.
  callback,

  /// Never loaded, and the sign-in goes on: another loopback address or
  /// port, a file, data or script URL, or an app's own scheme.
  block,

  /// An ordinary web page: the server's or the identity provider's.
  allow,
}

/// What a web view does with a navigation to [url] while a web sign-in
/// waits for [callbackPrefix] (`http://127.0.0.1:<port>`), for the server at
/// [serverUrls] (the address the sign-in was begun on). The server's own
/// origin loads even when it is on this device; any other loopback address
/// is a local service a page must not reach. The same rule runs in every UI
/// that shows the web view; its cases are in the core's
/// `test/fixtures/web_sign_in_navigation.json`.
WebSignInNavigation classifyWebSignInNavigation(
  String url, {
  required String callbackPrefix,
  required Iterable<String> serverUrls,
}) {
  final Uri callback;
  try {
    callback = Uri.parse(callbackPrefix);
  } on FormatException {
    return WebSignInNavigation.block;
  }
  return _classify(
    url,
    serverUrls: serverUrls,
    isCallback: (uri, ipv4) =>
        uri.scheme.toLowerCase() == 'http' &&
        uri.hasPort &&
        uri.port == callback.port &&
        ipv4 != null &&
        ipv4.join('.') == callback.host,
  );
}

/// The rules every sign-in page shares, around its own [isCallback], which
/// is asked of web addresses only.
WebSignInNavigation _classify(
  String url, {
  required Iterable<String> serverUrls,
  required bool Function(Uri uri, List<int>? ipv4) isCallback,
}) {
  final Uri uri;
  try {
    uri = Uri.parse(url.trim());
  } on FormatException {
    return WebSignInNavigation.block;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'about') {
    // A frame's own blank page, never a document from anywhere.
    final page = uri.path.toLowerCase();
    return page == 'blank' || page == 'srcdoc'
        ? WebSignInNavigation.allow
        : WebSignInNavigation.block;
  }
  if (scheme != 'http' && scheme != 'https') return WebSignInNavigation.block;
  final host = _webHost(uri.host);
  if (host == null) return WebSignInNavigation.block;
  final ipv4 = _ipv4(host);
  if (isCallback(uri, ipv4)) return WebSignInNavigation.callback;
  if (serverUrls.any((server) => _sameOrigin(uri, host, server))) {
    return WebSignInNavigation.allow;
  }
  if (_isLoopback(host, ipv4)) return WebSignInNavigation.block;
  return WebSignInNavigation.allow;
}

/// [classifyWebSignInNavigation] for a tool's own sign-in, which waits for
/// [callback], the server's public address of its callback: that exact origin
/// and path. The page starts on [signInUrl], whose origin loads even on this
/// device ([isOnThisDevice]); the core has checked it by then. Its cases are
/// in the core's `test/fixtures/tool_sign_in_navigation.json`.
WebSignInNavigation classifyToolSignInNavigation(
  String url, {
  required String callback,
  required String signInUrl,
}) {
  final Uri expected;
  try {
    expected = Uri.parse(callback);
  } on FormatException {
    return WebSignInNavigation.block;
  }
  return _classify(
    url,
    serverUrls: [signInUrl],
    isCallback: (uri, _) =>
        uri.path == expected.path &&
        _sameOrigin(uri, _webHost(uri.host)!, callback),
  );
}

/// Whether a web view reads [url]'s host as this device's own.
bool isOnThisDevice(Uri url) {
  final host = _webHost(url.host);
  return host != null && _isLoopback(host, _ipv4(host));
}

/// Where a web view finds a host.
enum WebViewHost {
  thisDevice,
  elsewhere,

  /// It loads nothing by it, or only what it makes of the host is known to it:
  /// one that isn't ASCII is mapped first, and can be an address then.
  unreadable,
}

/// Where a web view finds [url]'s host: on this device by an address or a name of
/// its own, one from its hosts file too.
WebViewHost webViewHostOf(Uri url) => switch (_hostRead(url)) {
  null => WebViewHost.unreadable,
  (final host, final ipv4)
      when _isLoopback(host, ipv4) || _hostsFileNames.contains(host) =>
    WebViewHost.thisDevice,
  _ => WebViewHost.elsewhere,
};

/// [url]'s host in the one form that [webViewHostOf] asks by: as [_webHost] reads
/// it, without its final dot, and its IPv4 address where it is one in any
/// spelling. Null for one a web view loads nothing by, or maps first.
(String host, List<int>? ipv4)? _hostRead(Uri url) {
  final read = _webHost(url.host);
  if (read == null ||
      _forbiddenInHost.hasMatch(read) ||
      // Dart's `host` drops the brackets of `[v1.a]`.
      url.authority.contains('[') && !read.contains(':')) {
    return null;
  }
  final host = read.endsWith('.') ? read.substring(0, read.length - 1) : read;
  // The final dot is the root's. An empty label anywhere else is none.
  if (host.split('.').any((label) => label.isEmpty)) return null;
  final ipv4 = _ipv4(host);
  if (ipv4 != null) return (host, ipv4);
  if (host.contains(':')) {
    try {
      Uri.parseIPv6Address(host);
    } on FormatException {
      return null;
    }
  } else if (_endsInNumber(host)) {
    return null;
  }
  return (host, null);
}

/// What hosts files call this computer, which a web view asks the system for: of
/// Debian and Fedora, and of Docker Desktop.
const _hostsFileNames = {
  'localhost.localdomain',
  'localhost4',
  'localhost4.localdomain4',
  'localhost6',
  'localhost6.localdomain6',
  'ip6-localhost',
  'ip6-loopback',
  'host.docker.internal',
  'gateway.docker.internal',
  'kubernetes.docker.internal',
};

/// The URL standard's forbidden domain code points that [_webHost] leaves,
/// without the colon of an IPv6 address.
final _forbiddenInHost = RegExp(r'[\x00-\x20\x7F"#%/<>?@\[\\\]^`{|}]');

/// [host] as a web view reads it before loading: percent-decoded, lower
/// case, without a final dot, and an IPv6 address without its brackets.
/// Null when it cannot be read, or is not ASCII: a web view maps such a
/// host (`127。0。0。1`, fullwidth digits) before reading it as an address,
/// and hands a real international name on in its `xn--` form.
String? _webHost(String host) {
  String decoded;
  try {
    decoded = Uri.decodeComponent(host).toLowerCase();
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
  if (decoded.codeUnits.any((unit) => unit > 0x7f)) return null;
  if (decoded.startsWith('[') && decoded.endsWith(']')) {
    decoded = decoded.substring(1, decoded.length - 1);
  }
  return decoded;
}

/// Whether [uri], whose host reads as [host], is exactly [serverUrl]'s
/// origin: scheme, host and port (80 or 443 when not written).
bool _sameOrigin(Uri uri, String host, String serverUrl) {
  final Uri server;
  try {
    server = Uri.parse(serverUrl.trim());
  } on FormatException {
    return false;
  }
  // Saved as typed, its page still comes by the name lookups know.
  final serverHost = _webHost(networkHost(server.host));
  return server.scheme.toLowerCase() == uri.scheme.toLowerCase() &&
      server.hasAuthority &&
      serverHost != null &&
      _sameHost(serverHost, host) &&
      server.port == uri.port;
}

/// Whether hosts [a] and [b], each as a web view reads it, are one host:
/// an IPv4 address in any spelling (`127.1`, `2130706433`, `0x7f.0.0.1`)
/// and an IPv6 address in any are read as the address, a name as itself.
bool _sameHost(String a, String b) {
  if (a.contains(':') || b.contains(':')) {
    try {
      final x = Uri.parseIPv6Address(a);
      final y = Uri.parseIPv6Address(b);
      return x.length == y.length &&
          Iterable<int>.generate(x.length).every((i) => x[i] == y[i]);
    } on FormatException {
      return false;
    }
  }
  final x = _ipv4(a);
  final y = _ipv4(b);
  if (x != null || y != null) {
    return x != null && y != null && x.join('.') == y.join('.');
  }
  return a == b;
}

bool _isLoopback(String host, List<int>? ipv4) {
  if (ipv4 != null) return _isLoopbackIpv4(ipv4);
  // A name that ends in a number and is still no address: a web view
  // refuses it, and nothing here loads it. (An IPv6 address may end in an
  // IPv4 one, and is read below.)
  if (!host.contains(':') && _endsInNumber(host)) return true;
  if (host.contains(':')) {
    final List<int> bytes;
    try {
      bytes = Uri.parseIPv6Address(host);
    } on FormatException {
      return true;
    }
    final head = bytes.sublist(0, 10);
    final zeroHead = head.every((b) => b == 0);
    final zeroToTwelve = zeroHead && bytes[10] == 0 && bytes[11] == 0;
    final mapped = zeroHead && bytes[10] == 0xff && bytes[11] == 0xff;
    // `::`, `::1`, an IPv4 address mapped (`::ffff:127.0.0.1`) or carried
    // in the old compatible form (`::127.0.0.1`).
    return (zeroToTwelve && bytes.sublist(12).every((b) => b == 0)) ||
        (zeroToTwelve &&
            bytes.sublist(12, 15).every((b) => b == 0) &&
            bytes[15] == 1) ||
        ((mapped || zeroToTwelve) && _isLoopbackIpv4(bytes.sublist(12)));
  }
  final name = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
  return name == 'localhost' || name.endsWith('.localhost');
}

bool _isLoopbackIpv4(List<int> address) =>
    address.first == 127 || address.every((b) => b == 0);

/// Whether the last label of [host] is a number, which makes it an IPv4
/// address to a web view, or no host at all (the URL standard's "ends in a
/// number").
bool _endsInNumber(String host) {
  final labels = host.split('.');
  if (labels.length > 1 && labels.last.isEmpty) labels.removeLast();
  final last = labels.last;
  return RegExp(r'^[0-9]+$').hasMatch(last) ||
      RegExp(r'^0[xX][0-9a-fA-F]*$').hasMatch(last);
}

/// [host] read as the URL standard reads an IPv4 host, as web views do
/// (`127.1`, `0x7f.0.0.1` and `2130706433` are all `127.0.0.1`), or null
/// when it is not one.
List<int>? _ipv4(String host) {
  if (!_endsInNumber(host)) return null;
  final parts = host.split('.');
  if (parts.length > 1 && parts.last.isEmpty) parts.removeLast();
  if (parts.length > 4) return null;
  final numbers = <int>[];
  for (final part in parts) {
    final number = _ipv4Number(part);
    if (number == null) return null;
    numbers.add(number);
  }
  for (final number in numbers.take(numbers.length - 1)) {
    if (number > 255) return null;
  }
  final room = 1 << (8 * (5 - numbers.length));
  if (numbers.last >= room) return null;
  var value = numbers.last;
  for (var i = 0; i < numbers.length - 1; i++) {
    value += numbers[i] << (8 * (3 - i));
  }
  return [value >> 24 & 255, value >> 16 & 255, value >> 8 & 255, value & 255];
}

int? _ipv4Number(String part) {
  if (part.isEmpty) return null;
  var digits = part;
  var radix = 10;
  if (digits.length >= 2 && digits.toLowerCase().startsWith('0x')) {
    digits = digits.substring(2);
    radix = 16;
  } else if (digits.length >= 2 && digits.startsWith('0')) {
    digits = digits.substring(1);
    radix = 8;
  }
  if (digits.isEmpty) return 0;
  final valid = switch (radix) {
    16 => RegExp(r'^[0-9a-f]+$', caseSensitive: false),
    8 => RegExp(r'^[0-7]+$'),
    _ => RegExp(r'^[0-9]+$'),
  };
  // Longer than any address holds: not one.
  if (!valid.hasMatch(digits) || digits.length > 12) return null;
  return int.parse(digits, radix: radix);
}

/// Every cookie Open WebUI itself sets in a browser (0.14.2 and 0.14.3:
/// `utils/sessions.py`, `utils/auth.py`, `utils/oauth.py`, `routers/mfa.py`,
/// and its session middleware): never carried into a sign-in window.
const Set<String> openWebUiOwnCookieNames = {
  'token',
  'refresh_token',
  'mfa_challenge',
  'oauth_session_id',
  'oauth_id_token',
  'device_cookie',
  'owui-session',
  'oui-session',
};

/// The cookies a web sign-in's window starts with for [server]: those the
/// account already sends it in its Cookie header (a sign-in proxy's
/// session, captured when it was added), so the proxy's own page is not
/// asked for again. Never Open WebUI's own ([openWebUiOwnCookieNames]), and
/// only a well-formed name and value (RFC 6265 token and cookie-octets).
/// The window sets them for [server]'s own address only, where the app's
/// client already sends them.
Map<String, String> webSignInProxyCookies(ServerConfig server) =>
    _proxyCookiesIn(cookiesFromHeaders(server.customHeaders));

/// The [cookies] a new sign-in left in the browser, at the proxy that turned
/// a web sign-in away with [refusal]. They go to that refusal's address
/// only, and only that sign-in goes on with them, once: a sign-out or a newer
/// sign-in since ended it.
final class OpenWebUiProxySignIn {
  const OpenWebUiProxySignIn(this.refusal, this.cookies);

  final OpenWebUiWebSignInException refusal;
  final Map<String, String> cookies;
}

/// [server] with [captured], what a new sign-in at its proxy left in the
/// browser, in place of the whole session it kept, with none when nothing
/// there is a proxy's: the window's store was
/// empty before, and a proxy drops cookies too (oauth2-proxy reads a stale
/// whole one before the chunks that replaced it). Only for a server whose
/// proxy just turned a request away: a browser does not say who set a
/// cookie, and an ordinary server's would make it look like one behind a
/// proxy.
ServerConfig withFreshProxyCookies(
  ServerConfig server,
  Map<String, String> captured,
) {
  final fresh = _proxyCookiesIn(captured);
  return server.copyWith(
    customHeaders: {
      for (final entry in server.customHeaders.entries)
        if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
      if (fresh.isNotEmpty)
        'Cookie': [
          for (final entry in fresh.entries) '${entry.key}=${entry.value}',
        ].join('; '),
    },
  );
}

Map<String, String> _proxyCookiesIn(Map<String, String> cookies) {
  final name = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
  // RFC 6265's cookie-value: these characters, all of them in quotes or none.
  const octets = r'[\x21\x23-\x2B\x2D-\x3A\x3C-\x5B\x5D-\x7E]*';
  final value = RegExp('^(?:$octets|"$octets")\$');
  return {
    for (final MapEntry(key: n, value: v) in cookies.entries)
      if (!openWebUiOwnCookieNames.contains(n) &&
          name.hasMatch(n) &&
          value.hasMatch(v))
        n: v,
  };
}

/// Why a web sign-in did not finish.
enum OpenWebUiWebSignInFailure {
  /// No sign-in was waiting, or it ran out of time (600 s), was replaced
  /// by another, or another sign-in finished meanwhile.
  expired,

  /// The callback was not one the server sends: wrong state, a missing or
  /// repeated code, a fragment, or anything else.
  unexpectedAnswer,

  /// The server lets no app keep a session (`ENABLE_BEARER_SESSIONS=false`).
  disabled,

  /// The server has no web sign-in for apps (before 0.14.2).
  unsupported,

  /// The account changed, or the session the code signs in to is another
  /// user's than the account's.
  superseded,

  /// The server refused the code (expired, used, or not this request's).
  refused,

  /// The sign-in proxy in front of the server turned the request away: the
  /// account keeps no session for it, or one that has run out.
  proxySignInRequired,

  /// The same, while an earlier sign-out is unfinished on this device: what
  /// it left could not be cleared now either, and no proxy cookie is sent
  /// until it is. Signing in at the proxy would not help.
  signOutUnfinished,
}

final class OpenWebUiWebSignInException implements Exception {
  const OpenWebUiWebSignInException(this.failure)
    : request = null,
      refusal = null;

  const OpenWebUiWebSignInException.expired()
    : this(OpenWebUiWebSignInFailure.expired);

  const OpenWebUiWebSignInException._atProxy(
    OpenWebUiWebSignInRequest this.request,
    String this.refusal,
  ) : failure = OpenWebUiWebSignInFailure.proxySignInRequired;

  final OpenWebUiWebSignInFailure failure;

  /// The account at the address whose proxy turned it away, with
  /// [OpenWebUiWebSignInFailure.proxySignInRequired] only.
  ServerConfig? get server => request?.server;

  /// The sign-in turned away, which waits at the proxy, and the name of this
  /// one refusal of it, with [server].
  final OpenWebUiWebSignInRequest? request;
  final String? refusal;

  /// Whether that sign-in still waits with this refusal.
  bool get waits => request?.waitingWith(refusal!) != null;

  @override
  String toString() => 'OpenWebUiWebSignInException(${failure.name})';
}

/// A web sign-in waiting for its callback. Held in memory only, never
/// stored or logged: its verifier is what makes the code worth anything.
final class OpenWebUiWebSignInRequest {
  OpenWebUiWebSignInRequest._({
    required this.callbackPrefix,
    required this.state,
    required this.verifier,
    required this.startedWithToken,
    required this.expiresAt,
  });

  /// A request with a fresh port, state and verifier. [takenPorts] are
  /// never used for the callback (the live Tailscale proxy's).
  /// [startedWithToken] is the auth state's token as it begins.
  factory OpenWebUiWebSignInRequest.start({
    required String? startedWithToken,
    Set<int> takenPorts = const {},
    Random? random,
  }) {
    final source = random ?? Random.secure();
    int port;
    do {
      port = 49152 + source.nextInt(65535 - 49152 + 1);
    } while (takenPorts.contains(port));
    final pkce = OidcPkce.generate(random: source);
    return OpenWebUiWebSignInRequest._(
      callbackPrefix: 'http://127.0.0.1:$port',
      state: oidcRandomToken(random: source),
      verifier: pkce.verifier,
      startedWithToken: startedWithToken,
      expiresAt: clock.now().add(openWebUiWebSignInLifetime),
    );
  }

  /// The callback the server sends the code to, and the redirect URI the
  /// exchange repeats: `http://127.0.0.1:<port>`, no path.
  final String callbackPrefix;

  final String state;
  final String verifier;
  final String? startedWithToken;
  final DateTime expiresAt;

  /// The server's request id, once it made one.
  String? sessionId;

  /// The account's server as the request was made to it: its code and
  /// verifier go to that account on that server only.
  ServerConfig? server;

  /// [server] with the proxy cookies its host just captured, which this
  /// sign-in goes through; null when there are none. The account gets them
  /// only with the session, as it commits.
  ServerConfig? through;

  /// Ended by another sign-in, a sign-out, the wipe or an account change.
  bool ended = false;

  /// The order its begin started in, among this app's web sign-ins; one that
  /// goes on from a proxy keeps its own.
  int turn = 0;

  /// The refusal it waits at the proxy with, until the sign-in that goes on
  /// from it takes its place, which ends it.
  String? _refusal;

  bool get atProxy => _refusal != null;

  /// The proxy in front of [server] turned it away: it waits there, without
  /// the cookies that did not pass.
  OpenWebUiWebSignInException turnedAway() {
    through = null;
    return OpenWebUiWebSignInException._atProxy(
      this,
      _refusal = oidcRandomToken(),
    );
  }

  /// What it waits at the proxy with, when that is [refusal] and nothing
  /// ended it.
  OpenWebUiWebSignInException? waitingWith(String refusal) =>
      !ended && _refusal == refusal
      ? OpenWebUiWebSignInException._atProxy(this, refusal)
      : null;

  String get codeChallenge => oidcS256Challenge(verifier);

  bool get expired => !clock.now().isBefore(expiresAt);

  /// The code in [callbackUrl] when it is this request's callback, exactly
  /// as the server sends it; otherwise throws
  /// [OpenWebUiWebSignInFailure.unexpectedAnswer].
  String codeFrom(String callbackUrl) {
    const unexpected = OpenWebUiWebSignInException(
      OpenWebUiWebSignInFailure.unexpectedAnswer,
    );
    final Uri uri;
    try {
      uri = Uri.parse(callbackUrl.trim());
    } on FormatException {
      throw unexpected;
    }
    final callback = Uri.parse(callbackPrefix);
    if (classifyWebSignInNavigation(
              callbackUrl,
              callbackPrefix: callbackPrefix,
              serverUrls: const [],
            ) !=
            WebSignInNavigation.callback ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.host != callback.host) {
      throw unexpected;
    }
    final Map<String, List<String>> parameters;
    try {
      parameters = uri.queryParametersAll;
    } on FormatException {
      throw unexpected;
    } on ArgumentError {
      throw unexpected;
    }
    final codes = parameters['code'];
    final states = parameters['state'];
    if (parameters.length != 2 ||
        codes == null ||
        codes.length != 1 ||
        states == null ||
        states.length != 1) {
      throw unexpected;
    }
    final code = codes.single;
    if (code.isEmpty ||
        code.length > 8192 ||
        !constantTimeEquals(states.single, state)) {
      throw unexpected;
    }
    return code;
  }

  @override
  String toString() => 'OpenWebUiWebSignInRequest(<redacted>)';
}

/// Whether [a] and [b] are equal, in a time that depends on their lengths
/// only.
bool constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return difference == 0;
}

/// The server's approval page for request [sessionId] on [serverUrl],
/// asking [provider]'s sign-in at once when given: a sign-in that starts
/// from the request is approved with the device's confirmation alone,
/// without the web's "confirm your identity" step.
Uri openWebUiApprovalUrl(
  String serverUrl,
  String sessionId, {
  String? provider,
}) {
  final base = Uri.parse(serverUrl);
  final path = base.path.endsWith('/')
      ? base.path.substring(0, base.path.length - 1)
      : base.path;
  return base.replace(
    path: '$path/auth/sessions/${Uri.encodeComponent(sessionId)}',
    queryParameters: provider == null ? null : {'provider': provider},
    fragment: null,
  );
}
