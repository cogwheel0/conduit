import 'dart:io';

import 'package:dio/dio.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';

import '../models/computer_models.dart';
import '../models/terminal_models.dart';
import 'terminal_service.dart';

/// Chat-scoped access to advertised Open Terminal Computer surfaces.
/// Viewer credentials remain in memory and never enter chat messages.
class ComputerService {
  ComputerService(this.terminal, this.server, this.scope);

  final TerminalService terminal;
  final TerminalServerInfo server;
  final String scope;
  String get chatId => isSavedTerminalChatScopeId(scope) ? scope : '';

  HttpClient _createHttpClient() => server.isSystem
      ? ServerTlsHttpClientFactory.createHttpClient(terminal.api.serverConfig)
      : HttpClient();

  /// Returns no capabilities for HTTP 404; other request errors propagate.
  Future<ComputerCapabilities> capabilities() async {
    try {
      final response = await terminal.requestComputer(
        server,
        'api/config',
        sessionScopeId: scope,
      );
      return ComputerCapabilities.fromJson(response.data);
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) {
        return const ComputerCapabilities();
      }
      rethrow;
    }
  }

  Uri _socketUri(String path) {
    final base = server.baseUrl.toString().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.parse('$base/$path');
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw const FormatException('Computer requires HTTP or HTTPS');
    }
    return uri.replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws');
  }

  Future<Map<String, dynamic>> _json(
    String path, {
    String method = 'GET',
    Object? data,
  }) async {
    final response = await terminal.requestComputer(
      server,
      path,
      sessionScopeId: scope,
      method: method,
      data: data,
    );
    if (response.data is! Map) {
      throw const FormatException('Invalid Computer response');
    }
    return Map<String, dynamic>.from(response.data as Map);
  }

  /// Reads an existing surface without activating or selecting tabs.
  /// An empty browser returns null; proxy connections require explicit
  /// takeover and [selectBrowserTab] before streaming. Tab creation is
  /// explicit through [createBrowserTab].
  ///
  /// Every operation here that asks the machine more than once takes
  /// [proceed], and asks it before each request after the first: it throws
  /// once the work is no longer wanted (another account, a stopped host, a
  /// view gone), and nothing more is sent.
  Future<ComputerConnection?> open(
    ComputerSurface surface, {
    void Function()? proceed,
  }) async {
    if (surface == ComputerSurface.desktop) {
      final info = await _json('desktop');
      final transport = info['transport'] ?? 'vnc';
      if (transport != 'frames' && transport != 'vnc') {
        throw const FormatException('Unsupported desktop transport');
      }
      return ComputerConnection(
        surface: surface,
        streamUri: _socketUri('desktop/stream'),
        transport: transport as String,
        token: terminal.authTokenForServer(server) ?? '',
        renewedToken: () => terminal.authTokenForServer(server),
        chatId: chatId,
        modelId: server.modelId,
        audioAvailable: info['audio'] == true,
        proxyCookies: terminal.proxyCookiesForServer(server),
        proxyHeaders: terminal.computerProxyHeadersForServer(server),
        createHttpClient: _createHttpClient,
      );
    }

    // Viewing or refreshing an empty browser must never create a tab.
    var tabs = await _listing(proceed);
    var rechecked = false;
    while (true) {
      final current = tabs.current;
      if (current == null) return null;
      proceed?.call();
      try {
        return _browserConnection(await _tab(current));
      } on DioException catch (error) {
        if (error.response?.statusCode != 404 || rechecked) rethrow;
        rechecked = true;
        proceed?.call();
        // The agent may have closed this tab. A removed server still fails
        // the fresh listing; do not misrepresent it as an empty browser.
        tabs = await _listing(proceed);
      }
    }
  }

  /// Which listing each machine answered last, and how many times that
  /// was decided, for this process (Open Terminal 0.19.3 removed
  /// `browser/tabs`, and the view of `browser/manage` is the only listing it
  /// has); kept per account session (its terminal service), as a template's
  /// machine is the user's.
  static final Expando<_Routes> _routes = Expando<_Routes>();

  _Routes get _known => _routes[terminal] ??= _Routes();

  /// The machine a request reaches. One address can stand for several
  /// instances of an Open WebUI template, which need not run one Open
  /// Terminal version: one per user, and per chat or per model for a
  /// template of that scope (Open WebUI's `machine_headers`).
  String get _machine => [
    server.baseUrl,
    if (server.requiresModelContext) server.modelId ?? '',
    if (server.requiresSavedChatContext) chatId,
  ].join('\n');

  /// Remembers [listing] for [machine], unless another decision came after
  /// the request that learned it began ([seen]).
  void _decide(String machine, _Listing listing, int seen) {
    final known = _known;
    if ((known.decided[machine] ?? 0) != seen) return;
    known.listings[machine] = listing;
    known.decided[machine] = seen + 1;
  }

  /// The browser's tabs and its current one (the active tab, else the one
  /// used last): from the listing the machine answered last, else the
  /// other one when that route is missing (404 or 405), so a machine
  /// upgraded or downgraded is followed. Any other failure is the
  /// machine's answer. [proceed] is asked before the second route.
  Future<_Listed> _listing([void Function()? proceed]) async {
    final machine = _machine;
    final seen = _known.decided[machine] ?? 0;
    final first = _known.listings[machine] ?? _Listing.tabs;
    try {
      return await _listed(first);
    } on DioException catch (error, stack) {
      if (!_routeMissing(error)) rethrow;
      proceed?.call();
      final other = first == _Listing.tabs ? _Listing.view : _Listing.tabs;
      try {
        final listed = await _listed(other);
        _decide(machine, other, seen);
        return listed;
      } on DioException catch (second) {
        if (_routeMissing(second)) Error.throwWithStackTrace(error, stack);
        rethrow;
      }
    }
  }

  static bool _routeMissing(DioException error) =>
      const {404, 405}.contains(error.response?.statusCode);

  Future<_Listed> _listed(_Listing listing) async {
    final response = switch (listing) {
      _Listing.tabs => await _json('browser/tabs'),
      // The current tab is the one its page is read from (`session_id`).
      _Listing.view => await _json(
        'browser/manage',
        method: 'POST',
        data: {'method': 'view'},
      ),
    };
    final tabs = response['tabs'];
    final named = switch (listing) {
      _Listing.tabs => response['current_session_id'],
      _Listing.view => response['session_id'],
    };
    // Watching needs only the current tab; the list is read for the Tabs
    // menu alone, so a tab in it that cannot be read stops only that.
    return (
      current: named is String && named.isNotEmpty ? named : null,
      tabs: tabs,
      listing: listing,
    );
  }

  /// The browser's tabs, the current one selected. [proceed] is asked
  /// before a second request (`browser/manage`'s view, where `browser/tabs`
  /// is missing) and throws once the list is no longer wanted.
  Future<List<ComputerBrowserTab>> browserTabs({
    void Function()? proceed,
  }) async {
    final (:current, :tabs, :listing) = await _listing(proceed);
    if (tabs is! List) throw const FormatException('Invalid browser tabs');
    return List.unmodifiable([
      for (final tab in tabs)
        ComputerBrowserTab.fromJson({
          ...Map<String, dynamic>.from(tab as Map),
          if (listing == _Listing.view)
            'selected': tab['session_id'] == current,
        }),
    ]);
  }

  /// Selects the tab and activates Chrome mode, changing server state.
  /// Throws [ComputerBrowserUnavailable] if the session cannot use Chrome.
  /// [proceed] is [open]'s, asked before the activation.
  Future<ComputerConnection> selectBrowserTab(
    String id, {
    void Function()? proceed,
  }) async {
    final session = await _tab(id);
    proceed?.call();
    return _connectBrowser(session);
  }

  /// The tab [id], as the machine answers for it. An answer for another tab
  /// is refused: what is watched, activated, kept and closed is always the
  /// tab asked for.
  Future<ComputerBrowserSession> _tab(String id) async {
    final session = ComputerBrowserSession.fromJson(
      await _json('browser/sessions/${Uri.encodeComponent(id)}'),
    );
    if (session.id != id) {
      throw const FormatException('The machine answered for another tab');
    }
    return session;
  }

  /// Creates and selects a Chrome tab at [url] (blank by default), cleaning
  /// up if activation fails.
  ///
  /// [proceed] is asked before each request after the first, and throws
  /// once the work is no longer wanted; the tab made is then closed while
  /// [mayCleanUp] allows (both default to yes).
  Future<ComputerConnection> createBrowserTab({
    String url = '',
    void Function()? proceed,
    bool Function()? mayCleanUp,
  }) async {
    final made = await _json(
      'browser/sessions',
      method: 'POST',
      data: {'url': url},
    );
    try {
      final session = ComputerBrowserSession.fromJson(made);
      proceed?.call();
      return await _activated(session);
    } catch (_) {
      // Failed Chrome startup must not consume the server's tab limit.
      await _closeMade(made['id'], mayCleanUp);
      rethrow;
    }
  }

  /// Closes [id], a tab just made, while [mayCleanUp] allows, keeping the
  /// error that ended its open whatever happens here.
  Future<void> _closeMade(Object? id, bool Function()? mayCleanUp) async {
    if (id is! String || id.isEmpty) return;
    try {
      if (mayCleanUp?.call() ?? true) await closeBrowserTab(id);
    } catch (_) {
      // The machine keeps it until it closes idle tabs.
    }
  }

  /// Where the machine's own browser reaches its listening [port]; null
  /// outside 1-65535. The host is fixed: a server's text never picks it.
  static Uri? portAddress(int port) => port < 1 || port > 65535
      ? null
      : Uri(scheme: 'http', host: 'localhost', port: port, path: '/');

  /// Watches the browser tab on [port]: [known], the tab made for the port
  /// before, while it is still on that port, wherever on it the user left it
  /// (a click on a port shows the tab on that port, and a tab in use is never
  /// navigated); else a new one made at [portAddress] as [createBrowserTab]
  /// makes one, and [ComputerPortTab.made] says so. Tabs are not listed:
  /// Open Terminal 0.19 has no listing, and every version answers for a tab
  /// by its id. Throws [ArgumentError] for a port outside 1-65535.
  ///
  /// [proceed] and [mayCleanUp] are [createBrowserTab]'s: asked before each
  /// request after the first, and before closing a tab this made. Whatever
  /// [proceed] throws ends the open as it is, never read as the machine's
  /// answer. [onGone] is told as soon as [known] is found gone or off the
  /// port, before a new tab is asked for, which can still fail.
  Future<ComputerPortTab> openBrowserAt(
    int port, {
    String? known,
    void Function()? proceed,
    bool Function()? mayCleanUp,
    void Function()? onGone,
  }) async {
    final address =
        portAddress(port) ?? (throw RangeError.range(port, 1, 65535, 'port'));
    if (known != null && known.isNotEmpty) {
      final session = await _missingAs404(() => _tab(known));
      final there = session != null && _atAddress(session.url, address);
      if (!there) onGone?.call();
      proceed?.call();
      if (there) {
        final connection = await _missingAs404(() => _activated(session));
        // Still on the port, by its activation's own answer.
        if (connection != null &&
            _atAddress(connection.browserSession?.url ?? '', address)) {
          return (connection: connection, made: false);
        }
        // Closed, or taken off the port, between the two: left as it is.
        onGone?.call();
        proceed?.call();
      }
    }
    final connection = await createBrowserTab(
      url: address.toString(),
      proceed: proceed,
      mayCleanUp: mayCleanUp,
    );
    return (connection: connection, made: true);
  }

  /// [request]'s answer, or null when the machine has no such tab.
  static Future<T?> _missingAs404<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on DioException catch (error) {
      if (error.response?.statusCode != 404) rethrow;
      return null;
    }
  }

  /// Whether [url] is on [address]'s port of the machine itself, whatever
  /// its path and query.
  static bool _atAddress(String url, Uri address) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.scheme == address.scheme &&
        uri.port == address.port &&
        (uri.host == 'localhost' || uri.host == '127.0.0.1');
  }

  Future<void> closeBrowserTab(String id) async {
    await _json(
      'browser/sessions/${Uri.encodeComponent(id)}',
      method: 'DELETE',
    );
  }

  /// [_connectBrowser], for a tab that must be watched now: one whose
  /// activation still answers a proxy did not start Chrome, so it is
  /// unavailable rather than waiting to be taken over.
  Future<ComputerConnection> _activated(ComputerBrowserSession session) async {
    final connection = await _connectBrowser(session);
    if (connection.requiresBrowserActivation) {
      throw const ComputerBrowserUnavailable();
    }
    return connection;
  }

  Future<ComputerConnection> _connectBrowser(
    ComputerBrowserSession session,
  ) async {
    if (!session.chromeAvailable) {
      throw const ComputerBrowserUnavailable(installed: false);
    }
    final selected = ComputerBrowserSession.fromJson(
      await _json(
        'browser/sessions/${Uri.encodeComponent(session.id)}',
        method: 'PATCH',
        data: {'mode': 'chrome', 'active': true},
      ),
    );
    // As [_tab]: the tab asked for, or nothing.
    if (selected.id != session.id) {
      throw const FormatException('Activation answered another tab');
    }
    return _browserConnection(selected);
  }

  ComputerConnection _browserConnection(ComputerBrowserSession selected) {
    if (!selected.chromeAvailable) {
      throw const ComputerBrowserUnavailable(installed: false);
    }
    return ComputerConnection(
      surface: ComputerSurface.browser,
      streamUri: _socketUri(
        'browser/view/${Uri.encodeComponent(selected.id)}/'
        '${Uri.encodeComponent(selected.token)}/stream',
      ),
      browserSession: selected,
      proxyCookies: terminal.proxyCookiesForServer(server),
      proxyHeaders: terminal.computerProxyHeadersForServer(server),
      createHttpClient: _createHttpClient,
      chatId: chatId,
      modelId: server.modelId,
    );
  }

  /// Renews the server's current tab without changing selection. Touching a
  /// previously watched session can otherwise win an inactive-tab selection
  /// tie. With [byId], for a window that watches only tabs it named, renews
  /// the watched tab itself, which needs no listing.
  ///
  /// A machine with no `browser/tabs` (Open Terminal 0.19.3 and later)
  /// renews the watched tab by its id too: its only listing, the view of
  /// `browser/manage`, reads the whole page each time. [proceed] is asked
  /// before that second request, and throws once the view has gone.
  Future<void> keepAlive(
    ComputerConnection connection, {
    bool byId = false,
    void Function()? proceed,
  }) async {
    final session = connection.browserSession;
    if (session == null) return;
    final watched = 'browser/sessions/${Uri.encodeComponent(session.id)}';
    final machine = _machine;
    final seen = _known.decided[machine] ?? 0;
    if (byId || _known.listings[machine] == _Listing.view) {
      await _json(watched);
      return;
    }
    try {
      await _json('browser/tabs');
    } on DioException catch (error) {
      if (!_routeMissing(error)) rethrow;
      _decide(machine, _Listing.view, seen);
      proceed?.call();
      await _json(watched);
    }
  }

  /// Sends a named key combination to the displayed surface and chat scope.
  Future<void> sendShortcut(ComputerConnection connection, String key) async {
    if (!RegExp(r'^[A-Za-z0-9_+]{1,100}$').hasMatch(key)) {
      throw const FormatException('Invalid keyboard shortcut');
    }
    // Uppercase letters imply Shift in the Linux desktop backend. Modifiers
    // must be explicit: Ctrl+S means save, while Ctrl+Shift+S means Save As.
    if (key.contains('+')) {
      key = key
          .split('+')
          .map((part) => part.length == 1 ? part.toLowerCase() : part)
          .join('+');
    }
    await terminal.requestComputer(
      server,
      connection.surface == ComputerSurface.desktop
          ? 'desktop/action'
          : 'browser/action',
      sessionScopeId: scope,
      method: 'POST',
      responseType: ResponseType.bytes,
      data: {
        if (connection.browserSession != null)
          'session_id': connection.browserSession!.id,
        'actions': [
          {'action': 'key', 'key': key},
        ],
      },
    );
  }
}

/// The machine's browser shows no live view: it did not start, or, where
/// [installed] is false, there is none. Only a session's answer tells the two
/// apart; the machine's config names the feature either way.
class ComputerBrowserUnavailable implements Exception {
  const ComputerBrowserUnavailable({this.installed = true});

  final bool installed;
}

/// A port's tab, watched by [ComputerService.openBrowserAt]: [made] when
/// that made it, rather than finding the port's tab again.
typedef ComputerPortTab = ({ComputerConnection connection, bool made});

/// Where a machine lists its browser's tabs: `browser/tabs` before Open
/// Terminal 0.19.3, the view of `browser/manage` from it.
enum _Listing { tabs, view }

/// An account session's machines: the listing each answered, and how many
/// times that was decided.
final class _Routes {
  final listings = <String, _Listing>{};
  final decided = <String, int>{};
}

/// A listing's answer: the current tab, and its list as the machine sent
/// it.
typedef _Listed = ({String? current, Object? tabs, _Listing listing});
