import 'dart:async';

import 'package:conduit/features/chat/widgets/chat_draft_queue_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';

/// The connection the user went to while a message waited; the chat's answers
/// are Orchard's.
const _harbour = HermesConnectionProfile(
  id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  name: 'Harbour',
  baseUrl: 'https://harbour.example',
  documentTrustPrincipalId: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
);
const _orchard = HermesConnectionProfile(
  id: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  name: 'Orchard',
  baseUrl: 'https://orchard.example',
  documentTrustPrincipalId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
);
const _quay = HermesConnectionProfile(
  id: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  name: 'Quay',
  baseUrl: 'https://quay.example',
  documentTrustPrincipalId: 'ffffffff-ffff-4fff-8fff-ffffffffffff',
);

/// Orchard is in use first.
final class _Connections extends HermesConfigController {
  var switchFails = false;

  @override
  HermesConfig build() => _config(_orchard);

  static HermesConfig _config(HermesConnectionProfile connection) =>
      HermesConfig(
        enabled: true,
        baseUrl: connection.baseUrl,
        apiKey: 'key',
        connectionId: connection.id,
      );

  @override
  String documentTrustPrincipalId() => connections
      .firstWhere((connection) => connection.id == state.connectionId)
      .documentTrustPrincipalId;

  @override
  List<HermesConnectionProfile> get connections => [_harbour, _orchard, _quay];

  @override
  HermesConnectionProfile? connectionForIdentity(String connectionIdentity) =>
      connections
          .where(
            (connection) =>
                HermesConfigController.connectionIdentityFor(connection) ==
                connectionIdentity,
          )
          .firstOrNull;

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async {
    if (switchFails) throw StateError('the keychain is locked');
    use(connections.firstWhere((connection) => connection.id == connectionId));
  }

  void use(HermesConnectionProfile connection) => state = _config(connection);
}

/// The Hermes servers, each asked under the connection in use.
final class _Hermes extends HermesApiService {
  _Hermes()
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: _harbour.baseUrl,
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final asked = <String>[];

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'new-1';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    asked.add(input);
    return 'run-1';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream<HermesRunEvent>.value(const HermesRunDone());
}

final class _HermesModel extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

/// The account's server answers nothing.
final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'server',
          url: 'https://server.example.test',
        ),
        workerManager: WorkerManager(),
      );
}

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() {
    ref.onDispose(close);
    return const SyncStatus();
  }

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  // What the sheet asks before the queue sends is the send's own answer.
  for (final (what, answer, meanwhile, sent) in [
    ('keeping the connection in use', false, 'nothing', true),
    ("switching to the chat's own", true, 'nothing', true),
    ('a switch that fails', true, 'fails', false),
    ('keeping one that is left before it goes', false, 'moves on', false),
  ]) {
    testWidgets("a waiting message's Send asks once: $what", (tester) async {
      final hermes = _Hermes();
      final asked = <String>[];
      final api = _Api();
      addTearDown(api.dispose);
      final db = AppDatabase(NativeDatabase.memory());
      await tester.runAsync(
        () => db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'chat-1',
                title: 'Tides',
                createdAt: 1,
                updatedAt: 1,
                bodySynced: const Value(true),
              ),
            ),
      );
      late _Connections connections;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWith((ref) => db),
            openWebUiDatabaseAccessProvider.overrideWithBuild(
              (_, _) => OpenWebUiDatabaseAccessPhase.open,
            ),
            apiServiceProvider.overrideWithValue(api),
            isAuthenticatedProvider2.overrideWithValue(true),
            isOnlineProvider.overrideWithValue(true),
            currentUserProvider2.overrideWithValue(
              const User(
                id: 'user-1',
                username: 'user',
                email: 'user@example.test',
                role: 'user',
              ),
            ),
            userPermissionsProvider.overrideWith(
              (ref) async => const <String, dynamic>{},
            ),
            syncEngineProvider.overrideWith(_Engine.new),
            socketServiceProvider.overrideWithValue(null),
            reviewerModeProvider.overrideWithValue(false),
            hermesConfigProvider.overrideWith(
              () => connections = _Connections(),
            ),
            hermesApiServiceProvider.overrideWithValue(hermes),
            selectedModelProvider.overrideWith(_HermesModel.new),
            chatDraftQueueAdmissionWaitProvider.overrideWithValue(() {
              if (meanwhile == 'moves on') connections.use(_quay);
              return null;
            }),
            hermesConnectionSwitchPromptProvider.overrideWithValue((
              name, {
              required removed,
              required withoutHistory,
              required chatId,
            }) async {
              asked.add(name);
              return answer;
            }),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatDraftQueueRow(),
              ),
            ),
          ),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatDraftQueueRow)),
      );
      container.read(hermesConfigProvider);
      final running = ChatMessage(
        id: 'told',
        role: 'assistant',
        content: 'At six.',
        timestamp: DateTime.utc(2026, 7, 14),
        isStreaming: true,
        metadata: {
          'transport': kHermesTransport,
          'hermesSessionId': 'tides',
          'hermesRunId': 'run-0',
          kHermesConnectionIdentityMetadataKey:
              HermesConfigController.connectionIdentityFor(_orchard),
        },
      );
      final chat = withChatStorageProvenance(
        Conversation(
          id: 'chat-1',
          title: 'Tides',
          createdAt: DateTime.utc(2026, 7, 14),
          updatedAt: DateTime.utc(2026, 7, 14),
          messages: [running],
        ),
        ChatStorageKind.openWebUi,
      );
      await tester.runAsync(
        () => rememberMixedHermesMessageProvenanceForTest(
          container,
          conversation: chat,
          assistantMessage: running,
        ),
      );
      container.read(activeConversationProvider.notifier).set(chat);
      final messages = container.read(chatMessagesProvider.notifier);
      messages.setMessages([running]);
      await tester.pump();
      final queue = container.read(chatDraftQueueProvider.notifier);
      expect(queue.enqueue('And high tide?'), isNotNull);
      // An answer that failed holds the queue for the user's Send, and the user
      // goes to another connection meanwhile.
      messages.setMessages([
        running.copyWith(
          isStreaming: false,
          error: const ChatMessageError(content: 'It stopped.'),
        ),
      ]);
      connections
        ..use(_harbour)
        ..switchFails = meanwhile == 'fails';
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await pumpDatabaseOperation(
            tester,
            () => db.customSelect('SELECT 1').get(),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await settle();
      expect(asked, isEmpty);
      await tester.tap(find.byKey(const Key('chat-draft-queue-row')));
      await settle();
      await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
      await settle();

      expect(asked, ['Orchard']);
      expect(hermes.asked, [if (sent) 'And high tide?']);
      final waiting = container.read(activeChatDraftQueueProvider);
      expect(
        [...?waiting?.drafts.map((draft) => draft.text)],
        [if (!sent) 'And high tide?'],
      );
      // Not sent, it waits for another Send, which asks again.
      if (!sent) {
        await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
        await settle();
        expect(asked, ['Orchard', 'Orchard']);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await pumpDatabaseOperation(tester, db.close);
    });
  }
}
