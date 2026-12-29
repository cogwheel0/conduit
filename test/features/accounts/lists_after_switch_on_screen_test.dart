import 'dart:async';

import 'package:conduit/features/channels/widgets/channel_list_tab.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/widgets/skill_suggestion_overlay.dart'
    show SuggestionSearchFailed;
import 'package:conduit/features/notes/widgets/notes_list_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _server = ServerConfig(
  id: 'harbour',
  name: 'Harbour',
  url: 'https://harbour.example',
);

final _who = NotifierProvider<_Who, String>(_Who.new);

final class _Who extends Notifier<String> {
  @override
  String build() => 'wren';

  set now(String who) => state = who;
}

Map<String, dynamic> _note(String who, String title) => {
  'id': 'both',
  'title': title,
  'user_id': who,
  'data': <String, dynamic>{},
  'created_at': 1767225600000000000,
  'updated_at': 1767225600000000000,
};

/// One account's lists, each with one entry named after it.
final class _Api extends ApiService {
  _Api(this.who, WorkerManager workers)
    : super(
        serverConfig: _server,
        workerManager: workers,
        authToken: 'token-$who',
      );

  final String who;
  bool away = false;

  /// What the answers wait for.
  Completer<void>? held;

  Future<T> _answer<T>(T answer) async {
    await held?.future;
    if (away) throw Exception('Service Unavailable');
    return answer;
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() => _answer((
    [
      {'id': 'both', 'name': '$who-list'},
    ],
    true,
  ));

  @override
  Future<List<Map<String, dynamic>>> getTools() => _answer([
    {'id': 'both', 'name': '$who-list'},
  ]);

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNotes({
    int? page,
    Object? authSnapshot,
  }) => _answer(([_note(who, '$who-list')], true));

  @override
  Future<List<Prompt>> getPrompts() => _answer([
    Prompt(command: '/both', title: '$who-list', content: 'Fold a sail.'),
  ]);

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}

/// Keeps no tools on the device.
final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Tool>> getLocalTools() async => const [];

  @override
  Future<void> saveLocalTools(List<Tool> tools) async {}

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Model extends SelectedModel {
  @override
  Model build() => const Model(id: 'tide', name: 'Tide');
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(quickPills: ['both']);
}

/// What a person sees of a list when the account changes while it is open: the
/// next account's, on its way, and nothing of the last one's.
void main() {
  final l10n = AppLocalizationsEn();
  final loads = find.byWidgetPredicate(
    (widget) =>
        widget is AdaptiveProgressIndicator ||
        widget is ConduitLoadingIndicator,
  );

  late Map<String, AppDatabase> stores;
  setUp(() {
    stores = {
      for (final who in ['wren', 'robin'])
        who: AppDatabase(NativeDatabase.memory()),
    };
    for (final store in stores.values) {
      addTearDown(store.close);
    }
  });

  Widget composer() => Align(
    alignment: Alignment.bottomCenter,
    child: ModernChatInput(onSendMessage: (_) {}, onFileAttachment: () {}),
  );

  const slash = 'prompts under /';
  const kept = 'notes kept on the device';
  for (final (what, place, open, failed)
      in <
        (String, Widget Function(), Future<void> Function(WidgetTester), Finder)
      >[
        (
          'channels',
          () => const ChannelListTab(),
          (_) async {},
          find.text(l10n.channelLoadError),
        ),
        (
          'tools in the message box and its + menu',
          composer,
          (tester) => tester.tap(find.byIcon(Icons.add)),
          find.text(l10n.failedToLoadTools),
        ),
        (
          'notes',
          () => const NotesListTab(),
          (_) async {},
          find.text(l10n.failedToLoadNotes),
        ),
        (
          kept,
          () => const NotesListTab(),
          (_) async {},
          find.text(l10n.failedToLoadNotes),
        ),
        (
          slash,
          composer,
          (tester) => tester.enterText(find.byType(EditableText), '/'),
          find.byType(SuggestionSearchFailed),
        ),
      ]) {
    // The device's own store does not fail for a server that is away.
    for (final away in [false, if (what != kept) true]) {
      testWidgets(
        '$what: ${away ? 'the last account\'s failure' : 'what the '
                  'last account had'} is gone while the next one\'s load',
        (tester) async {
          final workers = WorkerManager();
          final apis = {
            for (final who in ['wren', 'robin']) who: _Api(who, workers),
          };
          apis['wren']!.away = away;
          final opened = {'wren'};
          if (what == kept) {
            for (final who in apis.keys) {
              await stores[who]!.notesDao.mergeServerNote(
                serverRaw: _note(who, '$who-list, kept'),
                readerId: who,
              );
            }
          }
          final router = GoRouter(
            routes: [
              GoRoute(
                path: '/',
                builder: (_, _) => Scaffold(body: place()),
              ),
            ],
          );
          addTearDown(() async {
            // The tabs let go of the router as they go.
            await tester.pumpWidget(const SizedBox.shrink());
            NavigationService.detachRouter();
            router.dispose();
            workers.dispose();
          });
          NavigationService.attachRouter(router);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                primaryAccountKindProvider.overrideWithValue(
                  PrimaryAccountKind.openWebUi,
                ),
                isAuthenticatedProvider2.overrideWithValue(true),
                authTokenProvider3.overrideWith(
                  (ref) => 'token-${ref.watch(_who)}',
                ),
                currentUserProvider2.overrideWith((ref) {
                  final who = ref.watch(_who);
                  return User(
                    id: who,
                    username: who,
                    email: '$who@example.test',
                    role: 'user',
                  );
                }),
                activeServerProvider.overrideWith((ref) async => _server),
                apiServiceProvider.overrideWith((ref) => apis[ref.watch(_who)]),
                appDatabaseProvider.overrideWith((ref) {
                  final who = ref.watch(_who);
                  return what == kept && opened.contains(who)
                      ? stores[who]
                      : null;
                }),
                socketServiceProvider.overrideWithValue(null),
                optimizedStorageServiceProvider.overrideWithValue(_Storage()),
                selectedModelProvider.overrideWith(_Model.new),
                appSettingsProvider.overrideWith(_Settings.new),
                isChatStreamingProvider.overrideWithValue(false),
                webSearchAvailableProvider.overrideWithValue(false),
                imageGenerationAvailableProvider.overrideWithValue(false),
                userPermissionsProvider.overrideWith(
                  (ref) async => const <String, dynamic>{},
                ),
              ],
              child: MaterialApp.router(
                routerConfig: router,
                theme: AppTheme.light(TweakcnThemes.t3Chat),
                localizationsDelegates: conduitLocalizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
              ),
            ),
          );
          Future<void> frames(void Function() each) async {
            for (var frame = 0; frame < 8; frame++) {
              await tester.pump(const Duration(milliseconds: 50));
              each();
            }
          }

          await frames(() {});
          await open(tester);
          await frames(() {});
          // Some say so only once they have tried for a while.
          for (var tries = 0; away && tries < 90; tries++) {
            if (failed.evaluate().isNotEmpty) break;
            await tester.pump(const Duration(seconds: 1));
          }
          final last = find.textContaining('wren-list');
          expect(last, away ? findsNothing : findsWidgets);
          if (what == kept) {
            expect(find.text('wren-list, kept'), findsOneWidget);
          }
          expect(failed, away ? findsOneWidget : findsNothing);

          final hold = apis['robin']!.held = Completer<void>();
          final container = ProviderScope.containerOf(
            tester.element(find.byType(Scaffold)),
          );
          container.read(_who.notifier).now = 'robin';
          await frames(() {
            expect(last, findsNothing);
            expect(failed, findsNothing);
          });
          // The draft is the last account's too, and its list closed with it.
          if (what == slash) await open(tester);
          await frames(() {
            expect(last, findsNothing);
            expect(failed, findsNothing);
            expect(loads, findsWidgets);
          });
          // A store takes a moment to open.
          opened.add('robin');
          container.invalidate(appDatabaseProvider);
          hold.complete();
          await frames(() {
            expect(last, findsNothing);
            expect(failed, findsNothing);
          });
          expect(
            find.textContaining(
              what == kept ? 'robin-list, kept' : 'robin-list',
            ),
            findsWidgets,
          );
          // A store's watch ends a moment after the list is gone.
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }
  }
}
