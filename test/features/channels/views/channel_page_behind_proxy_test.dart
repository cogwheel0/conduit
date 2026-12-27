import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/features/auth/services/proxy_sign_in_again.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/test_fonts.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Open WebUI',
  url: 'https://open-webui.example',
  isActive: true,
  customHeaders: {'Cookie': 'proxy_session=ended'},
);
const _failed = 'Something went wrong. Please try again.';
const _empty = 'No messages yet. Start the conversation!';
const _user = User(
  id: 'me',
  username: 'ada',
  email: 'ada@example.com',
  role: 'user',
);

/// The channel page through the app's own router, with the app's own client
/// for the server, behind a sign-in proxy whose session has ended.
void main() {
  setUpAll(loadTestFonts);

  late _BehindProxy network;
  late ProviderContainer container;

  Future<void> settle(WidgetTester tester) async {
    for (var frame = 0; frame < 12; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    PreferencesStore.debugOverride(InMemoryKeyValueStore(<String, Object?>{}));
    addTearDown(PreferencesStore.debugReset);
    network = _BehindProxy();
    final database = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: database),
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_OpenWebUi.new),
        authStateManagerProvider.overrideWith(_SignedIn.new),
        activeServerProvider.overrideWith((ref) async => ref.watch(_active)),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWithValue(true),
        proxySignInShownInPlaceProvider.overrideWith(proxySignInShownByFlutter),
      ],
      retry: (_, _) => null,
    );
    container.read(apiAuthTokenMirrorProvider.notifier).set('token', account: 'server-1');
    container.listen(apiServiceProvider, (_, api) {
      api?.dio.httpClientAdapter = network;
    }, fireImmediately: true);
    await container.read(authStateManagerProvider.future);
    await container.read(activeServerProvider.future);
    container.read(apiServiceProvider);
    final router = container.read(goRouterProvider)..go('/channel/c1');
    addTearDown(() async {
      NavigationService.detachRouter();
      router.dispose();
      container.dispose();
      await database.close();
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const _App()),
    );
    await settle(tester);
  }

  testWidgets('says that it could not be read, beside the notice, and is there '
      'again once the proxy lets the app through', (tester) async {
    await open(tester);
    expect(find.text(_failed), findsOneWidget);
    expect(find.text(_empty), findsNothing);
    expect(find.text('Your proxy sign-in has ended.'), findsWidgets);
    // Nor do its threads, or the channels, count as read and empty.
    final thread = threadMessagesProvider('c1', 'm1');
    container.listen(thread, (_, _) {});
    await settle(tester);
    expect(container.read(thread).error, isFormatException);
    expect(container.read(channelsListProvider).hasError, isTrue);

    final asked = network.askedForMessages;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(network.askedForMessages, asked + 1);
    expect(find.text(_failed), findsOneWidget);

    container.read(_active.notifier).renew();
    await settle(tester);
    expect(find.text('Low tide at six.'), findsOneWidget);
    expect(find.text(_failed), findsNothing);
    expect(find.text('Your proxy sign-in has ended.'), findsNothing);
    expect(container.read(channelsListProvider).value?.single.id, 'c1');

    await tester.pumpWidget(const SizedBox.shrink());
    // The pause after the question whether the proxy asks.
    await tester.pump(const Duration(minutes: 1));
  });

  for (final (reason, older) in [
    ('the proxy comes in between', _Older.proxyPage),
    ('the server fails', _Older.serverError),
  ]) {
    testWidgets('older messages that fail to load because $reason leave those '
        'that are there, and come when scrolled to again', (tester) async {
      await open(tester);
      network
        ..newer = 50
        ..older = older;
      container.read(_active.notifier).renew();
      await settle(tester);
      expect(find.text('Newer 0'), findsOneWidget);

      Future<void> scrollUp() async {
        for (var i = 0; i < 6; i++) {
          await tester.drag(
            find.byType(Scrollable).first,
            const Offset(0, 1500),
          );
          await settle(tester);
        }
      }

      await scrollUp();
      expect(network.askedForOlder, greaterThan(0));
      expect(find.text('Newer 49'), findsOneWidget);
      expect(find.text(_failed), findsNothing);

      network.older = _Older.answered;
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -400));
      await settle(tester);
      await scrollUp();
      expect(find.text('Low tide at six.'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 1));
    });
  }
}

class _App extends ConsumerStatefulWidget {
  const _App();

  @override
  ConsumerState<_App> createState() => _AppState();
}

class _AppState extends ConsumerState<_App> {
  @override
  void initState() {
    super.initState();
    // As main.dart does.
    ref.listenManual(proxySignInNoticeProvider, (_, _) {});
  }

  @override
  Widget build(BuildContext context) => MaterialApp.router(
    routerConfig: ref.watch(goRouterProvider),
    theme: AppTheme.light(TweakcnThemes.t3Chat),
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
  );
}

final _active = NotifierProvider<_Active, ServerConfig>(_Active.new);

class _Active extends Notifier<ServerConfig> {
  @override
  ServerConfig build() => _server;

  /// The proxy's sign-in is done again: its new cookie is kept.
  void renew() => state = _server.copyWith(
    customHeaders: const {'Cookie': 'proxy_session=renewed'},
  );
}

final class _OpenWebUi extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.authenticated,
    token: 'token',
    user: _user,
  );
}

enum _Older { answered, proxyPage, serverError }

Map<String, Object?> _message(String id, String content, int minute) => {
  'id': id,
  'channel_id': 'c1',
  'user_id': 'other',
  'content': content,
  'created_at': 1790000000000000000 + minute * 60000000000,
  'user': {'id': 'other', 'name': 'Ada'},
};

/// Open WebUI for one with the proxy's new cookie; for any other the proxy's
/// own page, with status 200.
final class _BehindProxy implements HttpClientAdapter {
  int askedForMessages = 0;
  int askedForOlder = 0;

  /// The messages after the one from Ada, and how that one is answered then.
  int newer = 0;
  _Older older = _Older.answered;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    final admitted = '${options.headers['Cookie']}'.contains('renewed');
    var failsWith = admitted ? _Older.answered : _Older.proxyPage;
    if (path == '/api/v1/channels/c1/messages') {
      askedForMessages++;
      if ('${options.queryParameters['skip']}' != '0') {
        askedForOlder++;
        failsWith = older;
      }
    }
    if (failsWith == _Older.serverError) {
      return ResponseBody.fromString('{}', 500);
    }
    if (failsWith == _Older.proxyPage) {
      return ResponseBody.fromString(
        '<html><body>Sign in to the proxy</body></html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
    }
    final Object body = switch (path) {
      '/api/v1/channels/' => [
        {'id': 'c1', 'name': 'harbour'},
      ],
      '/api/v1/channels/c1' => {'id': 'c1', 'name': 'harbour'},
      '/api/v1/channels/c1/messages' =>
        [
              for (var i = 0; i < newer; i++)
                _message('n$i', 'Newer $i', newer - i),
              _message('m1', 'Low tide at six.', 0),
            ]
            .skip(int.parse('${options.queryParameters['skip'] ?? 0}'))
            .take(50)
            .toList(),
      '/api/v1/auths/' => {
        'id': 'me',
        'name': 'ada',
        'email': 'ada@example.com',
        'role': 'user',
      },
      '/api/v1/users/user/permissions' => {
        'features': {'channels': true},
      },
      _ => const <String, Object?>{},
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
