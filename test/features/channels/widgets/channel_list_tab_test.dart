import 'package:conduit/features/channels/widgets/channel_list_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

/// Answers a second after it was asked, as a server does.
final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'home',
          name: 'Home',
          url: 'https://openwebui.example.com',
        ),
        workerManager: WorkerManager(),
      );

  bool away = true;
  int asked = 0;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async {
    asked++;
    await Future<void>.delayed(const Duration(seconds: 1));
    if (away) throw Exception('Service Unavailable');
    return (
      [
        <String, dynamic>{'id': 'c1', 'name': 'garden-club'},
      ],
      true,
    );
  }
}

void main() {
  final words = find.text('Failed to load channels');
  final spinner = find.byType(AdaptiveProgressIndicator);
  final channel = find.textContaining('garden-club');

  Future<_Api> open(WidgetTester tester) async {
    final api = _Api();
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: ChannelListTab()),
        ),
      ],
    );
    addTearDown(router.dispose);
    NavigationService.attachRouter(router);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          authTokenProvider3.overrideWithValue('token'),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          activeServerProvider.overrideWith((ref) async => null),
          currentUserProvider2.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(api),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pump();
    expect((spinner.evaluate().length, words.evaluate().length), (1, 0));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    return api;
  }

  Future<void> staysSaid(WidgetTester tester, {required String after}) async {
    for (var frame = 0; frame < 100; frame++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(words, findsOneWidget, reason: '$after, frame $frame');
      expect(spinner, findsNothing, reason: '$after, frame $frame');
    }
  }

  testWidgets('channels that fail say so and stay so while they are tried '
      'again, until they are there', (tester) async {
    final api = await open(tester);
    final asked = api.asked;
    await staysSaid(tester, after: 'the first failure');
    expect(api.asked, greaterThan(asked + 2));

    api.away = false;
    await tester.pump(const Duration(seconds: 8));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(channel, findsOneWidget);
    expect(words, findsNothing);
  });

  testWidgets('Retry on channels spins until it is answered, and they are '
      'still tried again after it', (tester) async {
    final api = await open(tester);
    await tester.pump(const Duration(milliseconds: 50));
    final asked = api.asked;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(api.asked, asked + 1);
    expect((spinner.evaluate().length, words.evaluate().length), (1, 0));
    await tester.pump(const Duration(milliseconds: 1200));
    await tester.pump();
    await staysSaid(tester, after: 'Retry');

    api.away = false;
    await tester.pump(const Duration(seconds: 8));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(channel, findsOneWidget);
    // No try is left behind.
    await tester.pump(const Duration(minutes: 2));
  });

  testWidgets('Retry on channels brings them', (tester) async {
    final api = await open(tester);
    api.away = false;
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('Retry'));
    await tester.pump();
    // The app's own next try begins meanwhile and is the one that answers.
    for (var frame = 0; frame < 11; frame++) {
      expect(spinner, findsOneWidget, reason: 'frame $frame');
      expect(words, findsNothing, reason: 'frame $frame');
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(channel, findsOneWidget);
    await tester.pump(const Duration(minutes: 2));
  });
}
