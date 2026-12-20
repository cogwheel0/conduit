import 'package:meta/meta.dart';

/// A browser session on a terminal (Open Terminal's `/browser/sessions`).
///
/// Its pages load from a link that carries the session's [token], without
/// any credential of the user's: Open WebUI 0.13 swaps the terminal's token
/// for a signed ticket it checks itself. It passes the terminal's response
/// headers through as they are, so whether a page also runs sandboxed, at
/// an origin of its own, is up to the terminal.
@immutable
final class TerminalBrowserSession {
  const TerminalBrowserSession({
    required this.id,
    required this.token,
    this.url = '',
    this.title = '',
    this.mode = 'proxy',
  });

  final String id;
  final String token;
  final String url;
  final String title;

  /// `proxy` serves pages through the terminal, which is the only mode the
  /// app shows; `chrome` streams a browser running on the terminal.
  final String mode;
}

/// How a phone's preview may show a terminal's pages.
enum TerminalPreviewRoute {
  /// A signed browser session (Open WebUI 0.13.0 until 0.14.1, or the
  /// terminal itself): a ticket for that session only, in the address.
  session,

  /// The port proxy, with the terminal's credential added to the loads the
  /// app makes.
  proxy,
}

/// The routes a phone's preview may take to [server]'s ports, first choice
/// and fallback alike; none means the ports are listed but not opened.
///
/// | Terminal                                  | iOS  | Android |
/// |-------------------------------------------|------|---------|
/// | Open WebUI machine, 0.14.1 and later      | -    | -       |
/// | Open WebUI 0.13.0-0.14.0, browser session | S, P | S       |
/// | Open WebUI 0.13.0-0.14.0, no browser      | P    | -       |
/// | Open WebUI before 0.13.0, or unknown      | P    | -       |
/// | Direct terminal on another host           | S, P | S, P    |
/// | Direct terminal on an Open WebUI host     | S, P | -       |
///
/// S: a session, P: the port proxy, -: listed only.
/// (A direct terminal's session needs [browserFeature] too.) Through the
/// proxy an Open WebUI machine's page runs top-level, with its scripts on,
/// at the server's own address. Android's web view shares one cookie and
/// storage jar with single sign-on, whose `token` cookie (not HttpOnly) and
/// `localStorage.token` that page could read or use; a direct terminal on
/// the same host name as an Open WebUI server gets that cookie too, as
/// cookies are kept per host and not per port. So on Android the proxy is
/// never a route there, not even when a session fails to open. A session's
/// pages carry only a signed ticket for that session (see
/// [TerminalBrowserSession] on sandboxing). iOS gives each preview a store
/// of its own, so nothing of the account's is in it, and a sign-in proxy's
/// cookies are seeded there only for a session. From 0.14.1 the server has no
/// sessions, and a sign-in proxy's cookies would reach a proxied page only
/// where it could read them, so neither phone opens those. The Mac shows
/// every port from its own address with the credentials added outside the
/// page, and is not ruled here.
Set<TerminalPreviewRoute> terminalPreviewRoutes({
  required bool isDirect,
  required bool sharesAppStore,
  required bool onOpenWebUiHost,
  required bool liveFeatures,
  required bool browserFrames,
  required bool browserFeature,
}) {
  const session = TerminalPreviewRoute.session;
  const proxy = TerminalPreviewRoute.proxy;
  if (isDirect) {
    if (sharesAppStore && onOpenWebUiHost) return const {};
    return {if (browserFeature) session, proxy};
  }
  if (liveFeatures && !browserFrames) return const {};
  return {
    if (browserFrames && browserFeature) session,
    if (!sharesAppStore) proxy,
  };
}

/// What a listening port of a terminal opens in on a phone.
enum TerminalPhonePortOpening {
  /// The app's preview, by the routes [terminalPreviewRoutes] gives.
  preview,

  /// The Computer page, on a tab of the machine's own browser at the port.
  computer,

  /// Nothing, as the machine has no browser to open it in: listed, saying
  /// so.
  noBrowser,

  /// Nothing: listed only.
  listed,
}

/// What a phone opens a port of [terminalPreviewRoutes]'s terminal in: its
/// preview wherever that has a route; else the Computer page, where the
/// terminal opens browser tabs at an address (an Open WebUI machine from
/// 0.13.0, whose 0.14.1 and later serve no preview a phone may show, or a
/// direct terminal) and has a browser ([browserFeature]), and a line saying
/// so where it has none. An Open WebUI server before 0.13.0, or of unknown
/// version, has no such tabs: its ports are only listed. So are those of a
/// terminal made per chat ([perChat]): the page opens a port in a browser of
/// its own, no chat's, as a Mac pane does, and such a terminal has only its
/// chat's (the Mac has no pane for it).
///
/// | Terminal                                  | iOS     | Android  |
/// |-------------------------------------------|---------|----------|
/// | Open WebUI machine, 0.14.1 and later      | C / -!  | C / -!   |
/// | Open WebUI 0.13.0-0.14.0, browser session | preview | preview  |
/// | Open WebUI 0.13.0-0.14.0, no browser      | preview | -!       |
/// | Open WebUI before 0.13.0, or unknown      | preview | -        |
/// | Direct terminal on another host           | preview | preview  |
/// | Direct terminal on an Open WebUI host     | preview | C / -!   |
///
/// C: the Computer page with a browser; -!: listed, with the no-browser
/// line; -: listed. A terminal made per chat is listed (-) wherever C or -!
/// would be. The Computer page shows a picture of the page, which
/// runs in the machine's own browser and so never in the app's web view.
TerminalPhonePortOpening terminalPhonePortOpening({
  required bool isDirect,
  required bool sharesAppStore,
  required bool onOpenWebUiHost,
  required bool liveFeatures,
  required bool browserFrames,
  required bool browserFeature,
  required bool perChat,
}) {
  final routes = terminalPreviewRoutes(
    isDirect: isDirect,
    sharesAppStore: sharesAppStore,
    onOpenWebUiHost: onOpenWebUiHost,
    liveFeatures: liveFeatures,
    browserFrames: browserFrames,
    browserFeature: browserFeature,
  );
  if (routes.isNotEmpty) return TerminalPhonePortOpening.preview;
  if (!isDirect && !liveFeatures) return TerminalPhonePortOpening.listed;
  // Listed, without the line, whatever its browser: that is not why.
  if (perChat) return TerminalPhonePortOpening.listed;
  return browserFeature
      ? TerminalPhonePortOpening.computer
      : TerminalPhonePortOpening.noBrowser;
}

/// What a listening port of a terminal opens in on the Mac.
enum TerminalPortOpening {
  /// The Mac's own preview, through the terminal's port proxy.
  preview,

  /// The Computer viewer, on a tab of the machine's own browser.
  computer,

  /// Nothing: listed only.
  listed,
}

/// What the Mac opens a port of a terminal in. A direct terminal, and an
/// Open WebUI machine while the server has its port proxy ([portProxy]:
/// before 0.14.2, or of unknown version), open a preview. From 0.14.2 the
/// server opens a machine's port only in the machine's own browser, which
/// the Computer viewer shows, if it has one ([browserFeature]).
TerminalPortOpening terminalPortOpening({
  required bool isDirect,
  required bool portProxy,
  required bool browserFeature,
}) {
  if (isDirect || portProxy) return TerminalPortOpening.preview;
  return browserFeature
      ? TerminalPortOpening.computer
      : TerminalPortOpening.listed;
}

/// Everything the app needs to show a terminal port in its own web view.
///
/// The page prefers a [TerminalBrowserSession] from [openSession] and closes
/// it with [closeSession] when it goes away. Without one, or when the
/// terminal cannot open one, it falls back to the port proxy, sending
/// [bearerToken] only with the page loads it makes itself, to the terminal
/// that the app already sends it to. Each is offered only where [routes]
/// allows it ([terminalPreviewRoutes]).
@immutable
final class TerminalPortPreview {
  const TerminalPortPreview({
    required this.port,
    required this.terminalBaseUri,
    required this.routes,
    this.bearerToken,
    Future<TerminalBrowserSession> Function()? openSession,
    Future<void> Function(TerminalBrowserSession session)? closeSession,
    this.proxyCookies = const {},
  }) : _openSession = openSession,
       _closeSession = closeSession;

  final int port;

  /// The terminal's API root: Open WebUI's relay for its own terminals, or
  /// the direct connection's URL.
  final Uri terminalBaseUri;

  /// The routes this preview may take.
  final Set<TerminalPreviewRoute> routes;

  /// What the port proxy needs: Open WebUI's token for its own terminals,
  /// a direct terminal's key, or null for a direct one without a key.
  final String? bearerToken;

  final Future<TerminalBrowserSession> Function()? _openSession;

  /// Opens a browser session, where [routes] allows one.
  Future<TerminalBrowserSession> Function()? get openSession =>
      routes.contains(TerminalPreviewRoute.session) ? _openSession : null;

  final Future<void> Function(TerminalBrowserSession session)? _closeSession;

  /// Closes a session [openSession] opened.
  Future<void> Function(TerminalBrowserSession session)? get closeSession =>
      routes.contains(TerminalPreviewRoute.session) ? _closeSession : null;

  /// The cookies of a sign-in proxy in front of Open WebUI, by name, which
  /// its own terminals' pages need to get through it; empty otherwise. A web
  /// view with a private cookie store has to be given them.
  final Map<String, String> proxyCookies;

  /// The page the preview starts on.
  Uri get startUri => Uri.parse('http://localhost:$port/');

  /// The port proxy, or null where [routes] does not allow it.
  TerminalPreviewNavigator? proxyNavigator() =>
      routes.contains(TerminalPreviewRoute.proxy)
      ? TerminalPreviewNavigator.proxy(
          terminalBaseUri: terminalBaseUri,
          bearerToken: bearerToken,
        )
      : null;

  TerminalPreviewNavigator sessionNavigator(TerminalBrowserSession session) =>
      TerminalPreviewNavigator.session(
        terminalBaseUri: terminalBaseUri,
        session: session,
      );
}

/// What a preview does with a navigation its page starts.
sealed class TerminalPreviewDecision {
  const TerminalPreviewDecision();
}

/// Let the page load as it asked.
final class TerminalPreviewAllow extends TerminalPreviewDecision {
  const TerminalPreviewAllow();
}

/// Cancel it, and load [uri] with [headers] instead.
final class TerminalPreviewLoad extends TerminalPreviewDecision {
  const TerminalPreviewLoad(this.uri, this.headers);

  final Uri uri;
  final Map<String, String> headers;
}

/// Cancel it, and open [uri] outside the app.
final class TerminalPreviewOpenExternally extends TerminalPreviewDecision {
  const TerminalPreviewOpenExternally(this.uri);

  final Uri uri;
}

/// Cancel it.
final class TerminalPreviewBlock extends TerminalPreviewDecision {
  const TerminalPreviewBlock();
}

/// The cookies Open WebUI sets itself: its account token, its OAuth and MFA
/// state and its session. A sign-in proxy in front of it sets others, which
/// are the ones a terminal's preview may be given.
const openWebUiCookieNames = {
  'token',
  'oauth_session_id',
  'oauth_id_token',
  'oui-session',
  'owui-session',
  'mfa_challenge',
};

bool isTerminalPreviewPort(int port) => port > 0 && port <= 65535;

/// A history navigation or a form submission cannot be replayed as a GET.
bool terminalPreviewPreservesRequest({required bool history, String? method}) =>
    history || (method != null && method.toUpperCase() != 'GET');

/// Some hosts report a gesture directly. Others need both a tap and a
/// matching link activation to distinguish it from a scripted redirect.
bool terminalPreviewNeedsConfirmation({
  required bool userActivated,
  required bool linkActivated,
  required bool tapped,
}) => !userActivated && !(tapped && linkActivated);

/// Cookie assignments accepted by a private preview store.
List<String> terminalPreviewCookieAssignments(
  Map<String, String> cookies,
  Uri target,
) {
  if ((target.scheme != 'http' && target.scheme != 'https') ||
      target.host.isEmpty) {
    return const [];
  }
  final secure = target.scheme == 'https';
  return [
    for (final entry in cookies.entries)
      if (_cookieName.hasMatch(entry.key) && _cookieValue.hasMatch(entry.value))
        '${entry.key}=${entry.value}; path=/'
            '${secure ? '; secure; samesite=none' : ''}',
  ];
}

final _cookieName = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
final _cookieValue = RegExp(r'^[\x21\x23-\x2B\x2D-\x3A\x3C-\x5B\x5D-\x7E]*$');

const _localHosts = {'localhost', '127.0.0.1', '0.0.0.0', '::1'};

/// Whether [uri] is an address on the terminal's own machine, which a
/// preview shows through the terminal.
bool isTerminalLocalUri(Uri uri) =>
    (uri.scheme == 'http' || uri.scheme == 'https') &&
    _localHosts.contains(uri.host.toLowerCase());

String _withoutTrailingSlash(String path) =>
    path.endsWith('/') ? path.substring(0, path.length - 1) : path;

String _queryAndFragment(Uri uri) =>
    '${uri.hasQuery ? '?${uri.query}' : ''}'
    '${uri.hasFragment ? '#${uri.fragment}' : ''}';

/// Maps the pages of one preview between the address the app loads and the
/// address on the terminal's machine, and decides where each navigation the
/// page starts may go.
///
/// Through a browser session a page loads from
/// `{base}/browser/view/{id}/{token}/frame/{scheme}/{host}{path}`, the shape
/// Open WebUI's own client builds. Through the port proxy it loads from
/// `{base}/proxy/{port}{path}`.
@immutable
final class TerminalPreviewNavigator {
  TerminalPreviewNavigator.session({
    required Uri terminalBaseUri,
    required TerminalBrowserSession session,
  }) : _base = terminalBaseUri,
       _prefix =
           '${_withoutTrailingSlash(terminalBaseUri.path)}/browser/view/'
           '${Uri.encodeComponent(session.id)}/'
           '${Uri.encodeComponent(session.token)}',
       usesSession = true,
       headers = const {};

  TerminalPreviewNavigator.proxy({
    required Uri terminalBaseUri,
    String? bearerToken,
  }) : _base = terminalBaseUri,
       _prefix = '${_withoutTrailingSlash(terminalBaseUri.path)}/proxy',
       usesSession = false,
       headers = bearerToken == null || bearerToken.trim().isEmpty
           ? const {}
           : {'Authorization': 'Bearer ${bearerToken.trim()}'};

  final Uri _base;
  final String _prefix;

  /// Whether pages load through a browser session rather than the proxy.
  final bool usesSession;

  /// What the app sends with the page loads it makes itself. Empty through
  /// a session, and through the proxy of a direct terminal without a key.
  final Map<String, String> headers;

  /// Whether a page can be opened outside the app as it is: a session's
  /// links need no credential, but a proxy behind a token or key does.
  bool get pagesOpenElsewhere => headers.isEmpty;

  /// Where the page's own forms aimed at the terminal's machine are sent,
  /// `{origin}{prefix}` with the port and path to follow, or null when
  /// nothing needs doing.
  ///
  /// Open WebUI's proxy and Open Terminal's browser sessions give their
  /// pages a script that sends such a form through them. Open Terminal's
  /// own proxy shows a page as it is, so a form aimed at
  /// `http://localhost:{port}` would go to the phone itself, and the app
  /// could only load that address again without the form's data: neither
  /// platform hands over a post's body. Only a proxy that needs no
  /// credential can take the form, as the page's own requests carry none.
  String? get formTarget => usesSession || headers.isNotEmpty
      ? null
      : '${_base.scheme}://${_base.authority}$_prefix';

  /// The address the app loads to show [remote], an address on the
  /// terminal's machine.
  Uri pageUri(Uri remote) {
    final origin = '${_base.scheme}://${_base.authority}';
    final path = remote.path.isEmpty ? '/' : remote.path;
    if (usesSession) {
      final host = remote.host.contains(':') ? '[${remote.host}]' : remote.host;
      final authority = remote.hasPort ? '$host:${remote.port}' : host;
      return Uri.parse(
        '$origin$_prefix/frame/${remote.scheme}/'
        '${Uri.encodeComponent(authority)}$path${_queryAndFragment(remote)}',
      );
    }
    return Uri.parse(
      '$origin$_prefix/${remote.port}$path${_queryAndFragment(remote)}',
    );
  }

  /// The address on the terminal's machine that [page] shows, or null when
  /// [page] is not one of this preview's pages.
  Uri? remoteUri(Uri page) {
    if (!_isOwnOrigin(page) || !page.path.startsWith('$_prefix/')) {
      return null;
    }
    final rest = page.path.substring(_prefix.length + 1);
    if (usesSession) {
      if (!rest.startsWith('frame/')) return null;
      final parts = rest.substring('frame/'.length).split('/');
      if (parts.length < 2) return null;
      final scheme = parts[0];
      if (scheme != 'http' && scheme != 'https') return null;
      final String authority;
      try {
        authority = Uri.decodeComponent(parts[1]);
      } on ArgumentError {
        return null;
      } on FormatException {
        // Escapes that are not UTF-8, such as `%FF`.
        return null;
      }
      if (authority.isEmpty || authority.contains('/')) return null;
      final path = parts.skip(2).join('/');
      return Uri.tryParse(
        '$scheme://$authority/$path${_queryAndFragment(page)}',
      );
    }
    final slash = rest.indexOf('/');
    final port = int.tryParse(slash < 0 ? rest : rest.substring(0, slash));
    if (port == null || !isTerminalPreviewPort(port)) return null;
    final path = slash < 0 ? '' : rest.substring(slash + 1);
    return Uri.tryParse(
      'http://localhost:$port/$path${_queryAndFragment(page)}',
    );
  }

  /// Where a navigation to [target] in the main frame may go.
  ///
  /// The preview shows pages on the terminal's machine; any other web
  /// address opens outside the app, and the server's own pages outside the
  /// preview are not opened at all. A [history] navigation (back, forward,
  /// reload, or anything else the app cannot make again, such as a form
  /// post) and one the app [reissued] itself load as they are; any other
  /// page load through Open WebUI's proxy is made again by the app with
  /// [headers], which the page's own requests never carry.
  TerminalPreviewDecision decide(
    Uri target, {
    bool history = false,
    bool reissued = false,
  }) {
    if (target.scheme == 'about') return const TerminalPreviewAllow();
    if (target.scheme != 'http' && target.scheme != 'https') {
      return TerminalPreviewOpenExternally(target);
    }
    if (target.host.isEmpty || !isTerminalPreviewPort(target.port)) {
      return const TerminalPreviewBlock();
    }
    final remote = remoteUri(target);
    if (remote != null) {
      if (!isTerminalLocalUri(remote)) {
        return TerminalPreviewOpenExternally(remote);
      }
      if (headers.isNotEmpty && !history && !reissued) {
        return TerminalPreviewLoad(target, headers);
      }
      return const TerminalPreviewAllow();
    }
    if (_isOwnOrigin(target)) {
      // The session's own scripts and sockets live beside its pages.
      if (usesSession && target.path.startsWith('$_prefix/')) {
        return const TerminalPreviewAllow();
      }
      return const TerminalPreviewBlock();
    }
    if (isTerminalLocalUri(target)) {
      return TerminalPreviewLoad(pageUri(target), headers);
    }
    return TerminalPreviewOpenExternally(target);
  }

  /// A short form of [remote] for the preview's subtitle:
  /// `localhost:5173/docs?page=2`.
  static String displayAddress(Uri remote) {
    final path = remote.path == '/' ? '' : remote.path;
    return '${remote.authority}$path${_queryAndFragment(remote)}';
  }

  bool _isOwnOrigin(Uri uri) =>
      uri.scheme == _base.scheme &&
      uri.host.toLowerCase() == _base.host.toLowerCase() &&
      uri.port == _base.port;
}

/// Open WebUI 0.13 and Open Terminal pages report a link's destination to
/// the page that frames them rather than following it. Shown top-level, as
/// the apps show a preview, they post to themselves, so a preview's web view
/// runs this to follow them: the host's navigation rules then map an address
/// on the terminal's machine into the preview and send any other outside.
const terminalPreviewNavigationScript = r'''
(() => {
  'use strict';
  addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || typeof data !== 'object') return;
    if (typeof data.url !== 'string') return;
    if (data.type !== 'terminal-browser-navigate' &&
        data.type !== 'terminal-browser-popup') return;
    let url;
    try { url = new URL(data.url, location.href); } catch (_) { return; }
    if (url.protocol !== 'http:' && url.protocol !== 'https:') return;
    if (data.replace === true) location.replace(url.href);
    else location.assign(url.href);
  });
})();
''';
