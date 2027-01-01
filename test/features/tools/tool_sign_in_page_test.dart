import 'dart:async';
import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_items.dart';
import 'package:conduit/features/tools/tool_sign_in_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_sign_in.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/tools_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart'
    show
        DioException,
        Headers,
        HttpClientAdapter,
        RequestOptions,
        Response,
        ResponseBody;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../auth/views/support/web_sign_in_rig.dart';

const _server = ServerConfig(id: 's', name: 'S', url: 'https://chat.example');
const _ferry = Tool(
  id: 'server:mcp:ferry',
  name: 'Ferry desk',
  needsSignIn: true,
);
const _callback = 'https://chat.example/oauth/clients/mcp:ferry/callback';

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [
    _ferry,
    Tool(id: 'plain', name: 'Plain'),
  ];
}

/// The core's sign-ins, answered by the test.
final class _SignIns extends ToolSignIns {
  static Object? beginFailure;
  static Object? failure;
  static Completer<void>? hold;
  static final completed = <String>[];
  static final cancelled = <String>[];

  @override
  String? build() => null;

  @override
  Future<({String attempt, Uri signInUrl, String callback})> begin(
    String toolId,
  ) async {
    if (beginFailure case final failure?) throw failure;
    return (
      attempt: 'attempt-1',
      signInUrl: Uri.parse('https://login.example/authorize'),
      callback: _callback,
    );
  }

  @override
  Future<Tool> complete(String callbackUrl) async {
    completed.add(callbackUrl);
    await hold?.future;
    if (failure case final failure?) throw failure;
    return _ferry.copyWith(needsSignIn: false);
  }

  @override
  bool cancel(String attempt) {
    cancelled.add(attempt);
    return true;
  }
}

final _epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);

final class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();
  void change() => state = Object();
}

void main() {
  late WebSignInRig rig;
  late ProviderContainer container;
  final l10n = AppLocalizationsEn();

  setUp(() {
    rig = WebSignInRig(_server);
    InAppWebViewPlatform.instance = rig.webViews;
    _SignIns.beginFailure = _SignIns.failure = _SignIns.hold = null;
    _SignIns.completed.clear();
    _SignIns.cancelled.clear();
  });

  /// The chat, with a switch for each tool, and Ferry desk's switched on.
  Future<void> switchOn(WidgetTester tester) async {
    container = ProviderContainer(
      overrides: [
        toolsListProvider.overrideWith(_Tools.new),
        activeServerProvider.overrideWith((ref) async => _server),
        toolSignInProvider.overrideWith(_SignIns.new),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epoch),
        ),
        chatPicksSessionProvider.overrideWith(_Chat.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(toolsListProvider.future);
    await container.read(activeServerProvider.future);
    WidgetRef? ref;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: AdaptiveApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: GoRouter(
            routes: [
              GoRoute(
                path: '/',
                builder: (_, _) => Consumer(
                  builder: (_, widgetRef, _) {
                    ref = widgetRef;
                    return const Text('the chat');
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    setComposerOverflowSelection(
      ref!,
      actionId: ComposerOverflowActionIds.tool(_ferry.id),
      selected: true,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  }

  List<String> selected() => container.read(selectedToolIdsProvider);

  Future<NavigationActionPolicy?> navigate(
    String url, {
    bool mainFrame = true,
  }) async => await rig.lastWebView!.shouldOverrideUrlLoading!(
    // The page never touches the controller here.
    _NoController(),
    NavigationAction(
      request: URLRequest(url: WebUri(url)),
      isForMainFrame: mainFrame,
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('switching on a tool that wants a sign-in opens its site, and '
      'the tool is on once the user is signed in', (tester) async {
    await switchOn(tester);
    check(selected()).isEmpty();
    expect(find.text('Ferry desk'), findsWidgets);
    final asked = rig.lastWebView!.initialUrlRequest!;
    check(asked.url.toString()).equals('https://login.example/authorize');
    check(asked.headers).isNull();

    check(
      await navigate('https://login.example/next'),
    ).equals(NavigationActionPolicy.ALLOW);
    // A frame can't answer for the page.
    check(
      await navigate('$_callback?code=c&state=s', mainFrame: false),
    ).equals(NavigationActionPolicy.CANCEL);
    check(_SignIns.completed).isEmpty();

    for (var i = 0; i < 2; i++) {
      check(
        await navigate('$_callback?code=c&state=s'),
      ).equals(NavigationActionPolicy.CANCEL);
    }
    await settle(tester);
    check(_SignIns.completed).deepEquals(['$_callback?code=c&state=s']);
    check(selected()).deepEquals([_ferry.id]);
    expect(find.text('the chat'), findsOneWidget);
  });

  testWidgets('closed, it is off, a model\'s default too, and a late callback '
      'goes nowhere', (tester) async {
    await switchOn(tester);
    container.read(selectedToolIdsProvider.notifier).set([_ferry.id, 'plain']);
    Navigator.of(tester.element(find.text('Ferry desk').first)).pop();
    check(
      await navigate('$_callback?code=c&state=s'),
    ).equals(NavigationActionPolicy.CANCEL);
    await settle(tester);
    check(_SignIns.completed).isEmpty();
    check(_SignIns.cancelled).deepEquals(['attempt-1']);
    check(selected()).deepEquals(['plain']);
  });

  testWidgets('says why it did not work, with Retry', (tester) async {
    for (final (failure, text) in [
      (
        const ToolSignInException(ToolSignInFailure.declined),
        l10n.browserSignInErrorAccessDenied,
      ),
      (
        const ToolSignInException(ToolSignInFailure.notFinished),
        l10n.webSignInNotFinished,
      ),
      (const ApiError.timeout(), l10n.networkTimeoutError),
      (
        DioException(
          requestOptions: RequestOptions(),
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: 401,
            headers: Headers.fromMap({
              'content-type': ['text/html'],
            }),
          ),
        ),
        l10n.browserSignInErrorNetwork,
      ),
    ]) {
      _SignIns.failure = failure;
      if (find.text(l10n.retry).evaluate().isEmpty) {
        await switchOn(tester);
      } else {
        await tester.tap(find.text(l10n.retry));
        await settle(tester);
      }
      await navigate('$_callback?code=c&state=s');
      await settle(tester);
      expect(find.text(text), findsOneWidget);
    }
    _SignIns.beginFailure = const ToolSignInException(
      ToolSignInFailure.notSetUp,
    );
    await tester.tap(find.text(l10n.retry));
    await settle(tester);
    expect(find.text(l10n.toolSignInNotSetUp), findsOneWidget);
    check(selected()).isEmpty();
  });

  testWidgets('says what kept the server out of reach, as the app\'s client '
      'fails', (tester) async {
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    final api = ApiService(
      serverConfig: _server,
      workerManager: workers,
      authToken: 'token',
    );
    final network = _Network();
    api.dio.httpClientAdapter = network;
    final sent = api.captureAuthSnapshot();
    Future<Object> failureOf(Future<Object?> Function() ask) async {
      try {
        await ask();
      } catch (error) {
        return error;
      }
      throw StateError('it was answered');
    }

    for (final (failure, text) in [
      (const SocketException('unreachable'), l10n.networkGenericError),
      (
        const TailscaleRouteRefused(
          TailscaleRefusalReason.needsLogin,
          always: true,
        ),
        l10n.tailscaleAlwaysNotConnected,
      ),
      (401, l10n.authSessionExpired),
    ]) {
      network.failure = failure;
      final (begins, lists) = (await tester.runAsync(
        () async => (
          await failureOf(
            () => api.beginToolSignIn('ferry', authSnapshot: sent),
          ),
          await failureOf(ToolsService(api).getTools),
        ),
      ))!;

      _SignIns.beginFailure = begins;
      if (find.text(l10n.retry).evaluate().isEmpty) {
        await switchOn(tester);
      } else {
        await tester.tap(find.text(l10n.retry));
        await settle(tester);
      }
      expect(find.text(text), findsOneWidget, reason: 'begun: $failure');

      _SignIns.beginFailure = null;
      _SignIns.failure = lists;
      await tester.tap(find.text(l10n.retry));
      await settle(tester);
      await navigate('$_callback?code=c&state=s');
      await settle(tester);
      expect(find.text(text), findsOneWidget, reason: 'finished: $failure');
    }
  });

  testWidgets('a site that is down offers Retry, and one that asks something '
      'stays', (tester) async {
    await switchOn(tester);
    void answered(int status, {bool mainFrame = true}) =>
        rig.lastWebView!.onReceivedHttpError!(
          _NoController(),
          WebResourceRequest(
            url: WebUri('https://login.example/authorize'),
            isForMainFrame: mainFrame,
          ),
          WebResourceResponse(statusCode: status),
        );
    answered(403);
    answered(503, mainFrame: false);
    await tester.pump();
    expect(find.text(l10n.retry), findsNothing);
    answered(503);
    await tester.pump();
    expect(find.text(l10n.browserSignInErrorNetwork), findsOneWidget);
    expect(find.text(l10n.retry), findsOneWidget);
  });

  // #2143: as the other sign-in windows
  // (sign_in_window_later_host_test.dart). The user's own server is set to
  // Always too, as its callback is not the web view's to load.
  testWidgets('it stops at a later server that needs Tailscale where web views '
      'take no rule, says which, and after Retry the callback still signs in', (
    tester,
  ) async {
    TailscaleWebViewGate.debugEmbedRule = (
      router: TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides(const [
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
          (url: 'https://chat.example', routing: ServerTailscaleRouting.always),
        ]),
      sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
      takes: Future.value(WebViewRules.none),
    );
    addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
    await switchOn(tester);
    const later = 'https://ai.internal.lan/login';
    final sentence = find.text(l10n.signInNeedsTailscale('ai.internal.lan'));

    check(
      await navigate(later, mainFrame: false),
    ).equals(NavigationActionPolicy.CANCEL);
    await settle(tester);
    expect(find.byType(InAppWebView), findsOneWidget);

    check(await navigate(later)).equals(NavigationActionPolicy.CANCEL);
    // iOS reports the cancelled navigation as a failed one.
    rig.lastWebView!.onReceivedError!(
      _NoController(),
      WebResourceRequest(url: WebUri(later), isForMainFrame: true),
      WebResourceError(
        type: WebResourceErrorType.UNKNOWN,
        description: 'domain=WebKitErrorDomain, code=102, interrupted',
      ),
    );
    await settle(tester);
    expect(sentence, findsOneWidget);
    expect(find.byType(InAppWebView), findsNothing);
    check(_SignIns.cancelled).deepEquals(['attempt-1']);

    // One it was finishing: whatever becomes of it, the page says this.
    await tester.tap(find.text(l10n.retry));
    await settle(tester);
    final held = _SignIns.hold = Completer<void>();
    _SignIns.failure = StateError('refused');
    await navigate('$_callback?code=c&state=s');
    await tester.pump();
    await navigate(later);
    held.complete();
    await settle(tester);
    expect(sentence, findsOneWidget);
    check(selected()).isEmpty();
    _SignIns.hold = null;
    _SignIns.failure = null;

    await tester.tap(find.text(l10n.retry));
    await settle(tester);
    expect(sentence, findsNothing);
    await navigate('$_callback?code=c&state=s');
    await settle(tester);
    check(selected()).deepEquals([_ferry.id]);
  });

  // #2240: as the other sign-in windows.
  testWidgets('it says that the saved servers could not be read when that '
      'keeps the page out', (tester) async {
    TailscaleWebViewGate.debugEmbedRule = (
      router: TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides(const [], heldBack: true),
      sync: WebViewProxySync<TailscaleRouter>((_, _) async => true),
      takes: Future.value(WebViewRules.someHosts),
    );
    addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
    await switchOn(tester);
    rig.lastWebView!.onReceivedError!(
      _NoController(),
      WebResourceRequest(
        url: WebUri('https://ferry.example.org/authorize'),
        isForMainFrame: true,
      ),
      WebResourceError(
        type: WebResourceErrorType.CANNOT_CONNECT_TO_HOST,
        description: 'refused',
      ),
    );
    await settle(tester);
    expect(find.text(l10n.webPageServersUnread), findsOneWidget);
  });

  testWidgets('says so when the page itself leads to an address it doesn\'t '
      'load, not when a frame does', (tester) async {
    await switchOn(tester);
    const here = 'http://127.0.0.1:8191/authorize';
    check(
      await navigate(here, mainFrame: false),
    ).equals(NavigationActionPolicy.CANCEL);
    await settle(tester);
    expect(find.byType(InAppWebView), findsOneWidget);

    check(await navigate(here)).equals(NavigationActionPolicy.CANCEL);
    await settle(tester);
    expect(find.byType(InAppWebView), findsNothing);
    expect(find.text(l10n.browserSignInErrorNetwork), findsOneWidget);
    await tester.tap(find.text(l10n.retry));
    await settle(tester);
    expect(find.byType(InAppWebView), findsOneWidget);
  });

  testWidgets('it keeps the page it shows when that asks for another app', (
    tester,
  ) async {
    await switchOn(tester);
    final helper = WebUri('passkey-helper://sign-in');
    check(
      await rig.lastWebView!.shouldOverrideUrlLoading!(
        _NoController(),
        NavigationAction(request: URLRequest(url: helper), isForMainFrame: true),
      ),
    ).equals(NavigationActionPolicy.CANCEL);
    rig.lastWebView!.onReceivedError!(
      _NoController(),
      WebResourceRequest(url: helper, isForMainFrame: true),
      WebResourceError(
        type: WebResourceErrorType.UNKNOWN,
        description: 'domain=WebKitErrorDomain, code=102, interrupted',
      ),
    );
    await settle(tester);
    expect(find.byType(InAppWebView), findsOneWidget);
  });

  testWidgets('a store that can\'t be made ready offers Retry', (tester) async {
    rig.preferences.breakFence = true;
    await switchOn(tester);
    expect(find.text(l10n.retry), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('done under another dialog, it answers its own page only', (
    tester,
  ) async {
    await switchOn(tester);
    _SignIns.hold = Completer<void>();
    await navigate('$_callback?code=c&state=s');
    final page = tester.element(find.byType(ToolSignInPage));
    bool? answer;
    var answered = false;
    unawaited(
      showGeneralDialog<bool>(
        context: page,
        pageBuilder: (_, _, _) => const Text('Stop the reply?'),
      ).then((value) {
        answer = value;
        answered = true;
      }),
    );
    await settle(tester);
    _SignIns.hold!.complete();
    await settle(tester);

    check(answered).isFalse();
    expect(find.text('Stop the reply?'), findsOneWidget);
    expect(find.byType(ToolSignInPage), findsNothing);
    check(selected()).deepEquals([_ferry.id]);
    Navigator.of(tester.element(find.text('Stop the reply?'))).pop(false);
    await settle(tester);
    check(answer).equals(false);
    expect(find.text('the chat'), findsOneWidget);
  });

  testWidgets('another session of the account keeps what it has picked', (
    tester,
  ) async {
    await switchOn(tester);
    container.read(selectedToolIdsProvider.notifier).set([_ferry.id]);
    container.read(_epoch.notifier).change();
    await settle(tester);
    expect(find.text('the chat'), findsOneWidget);
    check(selected()).deepEquals([_ferry.id]);
  });

  testWidgets('another account closes it, and what was begun for the last is '
      'dropped', (tester) async {
    await switchOn(tester);
    container.read(_epoch.notifier).change();
    await settle(tester);
    expect(find.text('the chat'), findsOneWidget);
    check(_SignIns.cancelled).isNotEmpty();
    check(selected()).isEmpty();
  });

  testWidgets('the tool goes on in the chat it was switched on in only', (
    tester,
  ) async {
    await switchOn(tester);
    _SignIns.hold = Completer<void>();
    await navigate('$_callback?code=c&state=s');
    container.read(chatPicksSessionProvider.notifier).newConversation();
    _SignIns.hold!.complete();
    await settle(tester);
    expect(find.text('the chat'), findsOneWidget);
    check(selected()).isEmpty();
  });

  testWidgets('its store is its own on an iPhone, and the shared one, marked '
      'for wiping, on Android', (tester) async {
    await switchOn(tester);
    final iPhone = defaultTargetPlatform == TargetPlatform.iOS;
    check(rig.lastWebView!.initialSettings!.incognito).equals(iPhone);
    check(rig.markWhenBuilt).deepEquals([iPhone ? null : 'window']);
    await navigate('$_callback?code=c&state=s');
    await settle(tester);
    check(selected()).deepEquals([_ferry.id]);
  }, variant: const TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  }));

  test('its row says so instead of what the tool does, and is off whatever is '
      'picked', () {
    final items = buildComposerOverflowToolItems(
      l10n: l10n,
      availableTools: [
        _ferry.copyWith(description: 'Ferry times'),
        const Tool(id: 'plain', name: 'Plain', description: 'Plain words'),
      ],
      selectedToolIds: [_ferry.id, 'plain'],
    );
    check(
      items.map((item) => (item.subtitle, item.selected)),
    ).deepEquals([(l10n.signIn, false), ('Plain words', true)]);
  });
}

final class _Chat extends ChatPicksSession {
  @override
  Object build() => Object();
}

/// Fails every request with [failure], or answers it with that status.
final class _Network implements HttpClientAdapter {
  Object? failure;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => switch (failure) {
    final int status => ResponseBody.fromString(
      '{"detail": "no"}',
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    ),
    final failure => throw failure!,
  };

  @override
  void close({bool force = false}) {}
}

final class _NoController extends Fake implements InAppWebViewController {}
