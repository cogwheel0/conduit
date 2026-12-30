/// Whole Direct and Hermes turns on the chat page: nothing on it moves after
/// the last word.
library;

import 'dart:async';

import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:checks/checks.dart';
import 'package:drift/drift.dart' show DatabaseConnection, driftRuntimeOptions;
import 'package:flutter/rendering.dart';
import 'package:conduit_core/testing.dart';

class _WaitingDirectAdapter implements DirectProviderAdapter {
  StreamController<DirectStreamEvent> events =
      StreamController<DirectStreamEvent>();
  Completer<void> done = Completer<void>();
  Completer<void> asked = Completer<void>();
  var runs = 0;

  void prepareNextRun() {
    events = StreamController<DirectStreamEvent>();
    done = Completer<void>();
    asked = Completer<void>();
  }

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    runs++;
    if (!asked.isCompleted) asked.complete();
    return DirectCompletionRun(
      id: 'run-$runs',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: events.stream,
      cancelToken: CancelToken(),
      done: done.future,
    );
  }

  Future<void> finish() async {
    await events.close();
    if (!done.isCompleted) done.complete();
  }
}

class _AnsweringDesktopHermesApi extends HermesApiService
    implements HermesDesktopTurnService {
  _AnsweringDesktopHermesApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test',
          mode: HermesBackendMode.desktopGateway,
        ),
        dio: Dio(),
      );

  final events = StreamController<HermesRunEvent>();

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => 'desktop-session-1';

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async => HermesResponseStream(events: events.stream);
}

class _DesktopHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
    mode: HermesBackendMode.desktopGateway,
  );
}

class _IdleDirectDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

class _FixedDirectProfiles extends DirectConnectionProfilesController {
  _FixedDirectProfiles(this.profile);

  final DirectConnectionProfile profile;

  @override
  Future<List<DirectConnectionProfile>> build() async => [profile];
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Personalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _NoDrainEngine extends SyncEngine {
  _NoDrainEngine({this.hold = false});
  final bool hold;
  final gate = Completer<void>();

  /// Completes once a drain was asked for.
  final asked = Completer<void>();
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    if (!asked.isCompleted) asked.complete();
    if (hold) await gate.future;
  }

  // A pull drains too, and would arm a retry that nothing cancels: the real
  // engine's build, left out here, is what ends it with the container.
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<void> drainOutbox() async {}
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _Models extends Models {
  _Models(this.model);
  final Model model;

  @override
  Future<List<Model>> build() async => [model];
}

class _Selected extends SelectedModel {
  _Selected(this.model);
  final Model model;

  @override
  Model? build() => model;
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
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

/// A backend's model, what stands in for it, and how it says an answer.
typedef _Backend = ({
  Model model,
  DirectConnectionProfile? profile,
  List<Override> overrides,
  void Function(String words) says,
  void Function() ends,
});

_Backend _direct(AppDatabase local) {
  final profile = DirectConnectionProfile(
    id: 'local-profile',
    name: 'Local provider',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://localhost:11434',
  );
  final registry = DirectModelRegistry();
  final model = registry.replaceProfileModels(profile, [
    DirectRemoteModel(id: 'local-model'),
  ]).single;
  final adapter = _WaitingDirectAdapter();
  return (
    model: model,
    profile: profile,
    overrides: [
      directLocalDatabaseProvider.overrideWithValue(local),
      directModelRegistryProvider.overrideWithValue(registry),
      directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
      directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
      directProviderAdapterRegistryProvider.overrideWithValue(
        DirectProviderAdapterRegistry([adapter]),
      ),
    ],
    says: (words) => adapter.events.add(DirectContentDelta(words)),
    ends: () {
      adapter.events.add(const DirectStreamDone());
      adapter.finish();
    },
  );
}

_Backend _hermes(AppDatabase local) {
  final turn = _AnsweringDesktopHermesApi();
  return (
    model: hermesSyntheticModel(),
    profile: null,
    overrides: [
      directLocalDatabaseProvider.overrideWithValue(local),
      hermesConfigProvider.overrideWith(_DesktopHermesConfig.new),
      hermesApiServiceProvider.overrideWithValue(turn),
    ],
    says: (words) => turn.events.add(HermesTokenDelta(words)),
    ends: () {
      turn.events.add(const HermesRunDone());
      turn.events.close();
    },
  );
}

void main() {
  setUpAll(useTemporaryFolder);
  final warnedNot = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnedNot,
  );

  for (final (name, backend) in [('Direct', _direct), ('Hermes', _hermes)]) {
    for (final parts in [3, 20]) {
      for (final atEnd in [false, true]) {
        testWidgets('$name, an answer of $parts parts, '
            '${atEnd ? 'at the end' : 'pinned'}: its end moves nothing', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(400, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          PreferencesStore.debugOverride(InMemoryKeyValueStore());
          addTearDown(PreferencesStore.debugReset);
          final errorBuilder = ErrorWidget.builder;
          final onError = FlutterError.onError;
          final databases = [_database(), _database()];
          final on = backend(databases.last);
          final app = ProviderContainer(
            overrides: [
              ...openWebUiStorageOpenOverrides(database: databases.first),
              apiServiceProvider.overrideWithValue(null),
              socketServiceProvider.overrideWithValue(null),
              syncEngineProvider.overrideWith(_NoDrainEngine.new),
              isAuthenticatedProvider2.overrideWithValue(false),
              reviewerModeProvider.overrideWithValue(false),
              isOnlineProvider.overrideWithValue(true),
              activeConversationProvider.overrideWith(_Active.new),
              selectedModelProvider.overrideWith(() => _Selected(on.model)),
              modelsProvider.overrideWith(() => _Models(on.model)),
              optimizedStorageServiceProvider.overrideWithValue(_Storage()),
              conversationsProvider.overrideWith(_Conversations.new),
              foldersProvider.overrideWith(_Folders.new),
              toolsListProvider.overrideWith(_Tools.new),
              personalizationSettingsProvider.overrideWith(
                _Personalization.new,
              ),
              directConnectionProfilesProvider.overrideWith(
                switch (on.profile) {
                  final profile? => () => _FixedDirectProfiles(profile),
                  null => _NoProfiles.new,
                },
              ),
              ...on.overrides,
            ],
          );
          List<ChatMessage> chat() => app.read(chatMessagesProvider);
          try {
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
            await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
            await _settle(tester);
            check(chat().last.isStreaming).isTrue();
            on.says(_answer(parts));
            await _settle(tester);
            check(_lines(tester)).isNotEmpty();
            if (atEnd) {
              await tester.drag(
                find.byType(ChatTimelineViewport),
                const Offset(0, -9000),
              );
              await _settle(tester);
            }

            on.says('\n\nmarkLastx words.');
            on.ends();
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
            check(chat().last.isStreaming).isFalse();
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
        });
      }
    }
  }
}
