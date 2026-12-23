import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// Leaving the sign-in proxy's page, however it is left, gives the server
/// connection page back ready, and its answer is the one the page goes on
/// with.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // Frames: the button's spinner never settles.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  // The app's router refreshes on any change it follows (auth, the active
  // server, the backend), and a refresh leaves an awaited push unanswered.
  for (final refreshed in [false, true]) {
    for (final signedIn in [false, true]) {
      testWidgets('${signedIn ? 'signed in at' : 'back from'} the proxy page'
          '${refreshed ? ' after the router refreshed' : ''}: the page goes '
          'on with ${signedIn ? 'its cookie' : 'nothing'}, and Connect is '
          'ready again', (tester) async {
        debugIsWebViewSupportedOverride = true;
        addTearDown(() => debugIsWebViewSupportedOverride = null);
        final proxy = _SignInProxy();
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = proxy;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final harness = AdaptiveAuthHarness(server: server);
        addTearDown(harness.dispose);
        await tester.pumpWidget(
          harness.build(initialLocation: Routes.serverConnection),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey<String>('server-url-field')),
            matching: find.byType(EditableText),
          ),
          'https://proxied.example',
        );
        await tester.pump();
        final connect = find.byType(ConduitButton).last;
        final answers = Completer<void>();
        proxy.held = answers.future;
        await tester.tap(connect);
        await settle(tester);
        // What is checked is what is saved: the form takes no input meanwhile.
        final l10n = lookupAppLocalizations(const Locale('en'));
        await tester.tap(find.text(l10n.advancedSettings), warnIfMissed: false);
        await settle(tester);
        expect(find.byType(TailscaleServerRoutingSelector), findsNothing);
        answers.complete();
        await settle(tester);
        // The address check lets go of the proxy's answer through Dio's own
        // stream, whose cancel completes on the root zone's microtask queue:
        // one turn of it, and no time.
        await tester.runAsync(() async {});
        await settle(tester);
        expect(find.text('Proxy page'), findsOneWidget);

        if (refreshed) {
          harness.router.refresh();
          await settle(tester);
        }
        await tester.tap(find.text(signedIn ? 'Sign in' : 'Cancel'));
        // Not settled: a button left connecting spins for ever.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Proxy page'), findsNothing);
        expect(
          find.text('Proxy authentication failed'),
          signedIn ? findsNothing : findsOneWidget,
        );
        // Signed in, the page checks the server through the proxy's cookie.
        expect(
          proxy.asked.any((cookie) => cookie == 'proxy_session=signed'),
          signedIn,
        );
        final ready = tester.widget<ConduitButton>(connect);
        expect(ready.isLoading, isFalse);
        expect(ready.onPressed, isNotNull);

        await harness.unmount(tester);
      });
    }
  }

  // Sign in's Change fills the page in from the account in use, whose
  // connection carries the cookie its proxy sign-in captured.
  for (final (address, keepsCookie) in [
    ('https://open-webui.example', true),
    ('https://elsewhere.example', false),
  ]) {
    testWidgets('connecting to $address '
        '${keepsCookie ? 'keeps' : 'leaves behind'} the cookie captured for '
        'the account in use, and keeps the headers typed', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final proxy = _SignInProxy();
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = proxy;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final harness = AdaptiveAuthHarness(
        server: server.copyWith(
          customHeaders: const {
            'X-Team': 'blue',
            'Cookie': 'proxy_session=captured',
          },
        ),
      );
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.serverConnection),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey<String>('server-url-field')),
          matching: find.byType(EditableText),
        ),
        address,
      );
      await tester.pump();
      final connect = find.byType(ConduitButton).last;
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      const cookie = 'proxy_session=captured';
      expect(proxy.asked, isNotEmpty);
      expect(proxy.asked.toSet(), {keepsCookie ? cookie : null});
      expect(proxy.teams.toSet(), {'blue'});
      // What sign-in goes on with, and saves.
      expect(
        tester
            .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
            .config!
            .serverConfig
            .customHeaders,
        {'X-Team': 'blue', if (keepsCookie) 'Cookie': cookie},
      );

      await harness.unmount(tester);
    });
  }

  // Change fills the form from the account just signed out of, before what
  // that sign-out left was cleared.
  for (final clears in [true, false]) {
    testWidgets('an earlier sign-out is ${clears ? 'finished' : 'not '
        'finishable'} as Connect is pressed: the cookie the form remembers is '
        'forgotten, and the new one is ${clears ? 'kept' : 'refused, and why '
        'is said'}', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final proxy = _SignInProxy();
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = proxy;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final harness = AdaptiveAuthHarness(
        server: server.copyWith(
          customHeaders: const {'Cookie': 'proxy_session=old'},
        ),
      );
      addTearDown(harness.dispose);
      harness.signOutUnfinished(clears: clears);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.serverConnection),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey<String>('server-url-field')),
          matching: find.byType(EditableText),
        ),
        server.url,
      );
      await tester.pump();
      final connect = find.byType(ConduitButton).last;
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      expect(proxy.asked.toSet(), {null});
      expect(
        tester
            .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
            .config!
            .serverConfig
            .customHeaders,
        isEmpty,
      );
      await tester.tap(find.text('Sign in'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(
        find.text(l10n.earlierSignInNotCleared),
        clears ? findsNothing : findsOneWidget,
      );
      expect(proxy.asked.contains('proxy_session=signed'), clears);
      await harness.unmount(tester);
    });
  }
}

/// A sign-in proxy every request reaches: each path answers its sign-in
/// page. Answered in memory, so nothing waits on a network.
final class _SignInProxy extends HttpOverrides {
  /// The `Cookie` header of each request.
  final asked = <String?>[];

  /// Completes when answers may go out.
  Future<void> held = Future<void>.value();

  /// The `X-Team` header of each request.
  final teams = <String?>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(this);
}

final class _Client implements HttpClient {
  _Client(this.proxy);

  final _SignInProxy proxy;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request(proxy);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Request implements HttpClientRequest {
  _Request(this.proxy);

  final _SignInProxy proxy;

  @override
  final HttpHeaders headers = _Headers();

  @override
  Future<HttpClientResponse> close() async {
    proxy.asked.add(headers.value(HttpHeaders.cookieHeader));
    proxy.teams.add(headers.value('X-Team'));
    await proxy.held;
    return _Response();
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Response extends Stream<List<int>> implements HttpClientResponse {
  final _body = utf8.encode('<html><body>Sign in</body></html>');

  @override
  int get statusCode => HttpStatus.ok;

  @override
  String get reasonPhrase => 'OK';

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  X509Certificate? get certificate => null;

  @override
  HttpHeaders get headers =>
      _Headers()..set(HttpHeaders.contentTypeHeader, 'text/html');

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    // Cancelled with a future of this zone: a plain stream's is the root
    // zone's, which fake time never completes.
    final body = StreamController<List<int>>(onCancel: () async {})..add(_body);
    unawaited(body.close());
    return body.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Headers implements HttpHeaders {
  final _values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      _values[name.toLowerCase()] = ['$value'];

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      (_values[name.toLowerCase()] ??= []).add('$value');

  @override
  String? value(String name) => _values[name.toLowerCase()]?.join(', ');

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  void forEach(void Function(String name, List<String> values) action) =>
      _values.forEach(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
