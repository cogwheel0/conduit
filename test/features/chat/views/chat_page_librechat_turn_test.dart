/// A whole LibreChat turn on the chat page, from the message to the server's
/// last event, which gives the answer its id: nothing on the page moves after
/// its last word.
library;


import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show DatabaseConnection, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

AppDatabase _database() => AppDatabase(
  DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true),
);

/// As many blocks as a finished answer shows in several frames.
String _answer(int parts) => [
  for (var i = 0; i < parts; i++) ...[
    '## Part ${i + 1}',
    'mark${i}x the tide comes in slowly over the **flat sand** and turns.',
    '- one\n- two\n- three',
    '```dart\nfinal tide = $i;\n```',
  ],
].join('\n\n');

final _mark = RegExp(r'mark\w+x');

/// The top of every marked line between the bars.
Map<String, double> _lines(WidgetTester tester) {
  final lines = <String, double>{};
  void visit(RenderObject node) {
    if (node is RenderParagraph && node.hasSize) {
      final mark = _mark.firstMatch(node.text.toPlainText())?[0];
      final top = node.localToGlobal(Offset.zero).dy;
      if (mark != null && top > 90 && top < 700) lines[mark] = top;
    }
    node.visitChildrenForSemantics(visit);
  }

  final list = find.byType(ChatTimelineViewport).evaluate().firstOrNull;
  if (list != null) visit(list.renderObject!);
  return lines;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

void main() {
  setUpAll(useTemporaryFolder);
  final warnedNot = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnedNot,
  );

  for (final parts in [3, 20]) {
    for (final atEnd in [false, true]) {
      testWidgets(
        'an answer of $parts parts, ${atEnd ? 'at the end' : 'pinned'}: '
        'its end moves nothing',
        (tester) async {
          tester.view.physicalSize = const Size(400, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          PreferencesStore.debugOverride(InMemoryKeyValueStore());
          addTearDown(PreferencesStore.debugReset);
          final errorBuilder = ErrorWidget.builder;
          final onError = FlutterError.onError;
          final fake = FakeLibreChatServer()..addUser();
          final server = ScriptedLibreChat(fake);
          final databases = [for (var i = 0; i < 3; i++) _database()];
          final [libreChat, openWebUi, direct] = databases;
          final app = ProviderContainer(
            overrides: [
              ...openWebUiStorageOpenOverrides(database: openWebUi),
              preferredBackendProvider.overrideWith(_Preferred.new),
              secureStorageProvider.overrideWithValue(
                InMemorySecureKeyValueStore(),
              ),
              libreChatHttpAdapterProvider.overrideWithValue(fake),
              libreChatDatabaseProvider.overrideWith(
                (ref) =>
                    ref.watch(libreChatSessionProvider).asData?.value
                        is LibreChatSignedInState
                    ? libreChat
                    : null,
              ),
              directLocalDatabaseProvider.overrideWithValue(direct),
              isOnlineProvider.overrideWithValue(true),
              libreChatStopFallbackProvider.overrideWithValue(Duration.zero),
              activeConversationProvider.overrideWith(_Active.new),
              isAuthenticatedProvider2.overrideWithValue(false),
              reviewerModeProvider.overrideWithValue(false),
              socketServiceProvider.overrideWithValue(null),
              apiServiceProvider.overrideWithValue(null),
              syncEngineProvider.overrideWith(_IdleSyncEngine.new),
              legacyConversationCachePurgerProvider.overrideWith(
                (ref) => () async {},
              ),
            ],
          )..listen(chatMessagesProvider, (_, _) {});
          try {
            await pumpDatabaseOperation(tester, () async {
              const at = LibreChatServer(baseUrl: 'https://chat.example.com');
              final auth = LibreChatAuthService(at, adapter: fake);
              final signedIn = await auth.signIn(
                email: 'dev@example.com',
                password: 'devpassword',
              ) as LibreChatSignedIn;
              auth.close();
              await app
                  .read(libreChatAccountsProvider)
                  .saveSignedIn(
                    server: at,
                    session: signedIn.session,
                    info: LibreChatServerInfo.fromJson(const {
                      'appTitle': 'Harbour home',
                      'emailLoginEnabled': true,
                      'serverDomain': '',
                    }),
                  );
              app
                ..listen(libreChatSessionProvider, (_, _) {})
                ..listen(libreChatModelCatalogProvider, (_, _) {});
              await app.read(libreChatSessionProvider.future);
              final models = await app.read(
                libreChatModelCatalogProvider.future,
              );
              app.read(selectedModelProvider.notifier).set(models.single);
            });
            await tester.pumpWidget(
              UncontrolledProviderScope(
                container: app,
                child: MaterialApp(
                  theme: AppTheme.light(TweakcnThemes.t3Chat),
                  localizationsDelegates: conduitLocalizationsDelegates,
                  supportedLocales: AppLocalizations.supportedLocales,
                  home: const ChatPage(),
                ),
              ),
            );
            await _settle(tester);

            await tester.enterText(find.byType(TextField), 'markAskedx tides?');
            await tester.pump();
            final opened = server.nextStream;
            List<String>? ahead;
            app.listen(turnOnItsWayProvider, (_, turn) {
              ahead ??= turn == null
                  ? null
                  : [for (final message in turn.turn) message.id];
            });
            await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
            await tester.pump();
            final question = tester.element(find.text('markAskedx tides?'));
            await pumpDatabaseOperation(tester, () => opened);
            await _settle(tester);
            // The rows that the page showed at the press are those in the chat.
            check([
              for (final message in app.read(chatMessagesProvider)) message.id,
            ]).deepEquals(ahead!);
            check(
              tester.element(find.text('markAskedx tides?')),
            ).identicalTo(question);
            final whole = '${_answer(parts)}\n\nmarkLastx words.';
            server.created('q-srv', 'markAskedx tides?');
            final cut = whole.length - 40;
            server.text('a-early', whole.substring(0, cut));
            await _settle(tester);
            check(_lines(tester)).isNotEmpty();
            // The question stays at the top.
            check(_lines(tester)['markAskedx']).isNotNull().isLessThan(200);
            if (atEnd) {
              await tester.drag(
                find.byType(ChatTimelineViewport),
                const Offset(0, -9000),
              );
              await _settle(tester);
            }
            final shown = app.read(chatMessagesProvider).last;
            check(shown.isStreaming).isTrue();

            server.finish('a-srv', whole);
            Map<String, double>? before;
            var compared = 0;
            for (var frame = 0; frame < 60; frame++) {
              await tester.pump(const Duration(milliseconds: 16));
              final lines = _lines(tester);
              if (before != null) {
                check(because: 'frame $frame', lines).deepEquals(before);
                compared++;
              } else if (find
                  .byKey(const ValueKey('actions'))
                  .evaluate()
                  .isNotEmpty) {
                before = lines;
                check(lines).isNotEmpty();
                if (atEnd) check(lines).containsKey('markLastx');
              }
            }
            check(compared).isGreaterThan(0);
            final ended = app.read(chatMessagesProvider).last;
            check(ended.id).equals('a-srv');
            check(ended.id).not((it) => it.equals(shown.id));
          } finally {
            app.read(chatMessagesProvider.notifier)
              ..clearMessages()
              ..finishStreaming();
            await tester.pumpWidget(const SizedBox.shrink());
            app.dispose();
            await _settle(tester);
            for (final database in databases) {
              await pumpDatabaseOperation(tester, database.close);
            }
            ErrorWidget.builder = errorBuilder;
            FlutterError.onError = onError;
          }
        },
      );
    }
  }
}
