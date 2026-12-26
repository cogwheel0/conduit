import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The connection in use. The chats are on the other one.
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

final class _TwoConnections extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: _harbour.baseUrl,
    apiKey: 'key',
    connectionId: _harbour.id,
  );

  @override
  String documentTrustPrincipalId() => _harbour.documentTrustPrincipalId;

  @override
  List<HermesConnectionProfile> get connections => [_harbour, _orchard];
}

/// Harbour's gateway, which may answer otherwise after a reconnect.
final class _Gateway extends HermesApiService
    implements HermesSessionHistoryService {
  _Gateway()
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: _harbour.baseUrl,
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  var takes = false;

  /// The words each new session was given.
  final created = <List<String?>>[];

  @override
  Future<bool> takesSessionHistory() async => takes;

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    List<Map<String, String>> history = const [],
  }) async {
    created.add([for (final message in history) message['content']]);
    return 'new-${created.length}';
  }

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async => HermesResponseStream(
    events: Stream<HermesRunEvent>.value(const HermesRunDone()),
    sessionId: sessionId,
  );
}

final class _HermesModel extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

ChatMessage _answer(String id, String content, {bool streaming = false}) =>
    ChatMessage(
      id: id,
      role: 'assistant',
      content: content,
      timestamp: DateTime.utc(2026, 7, 14),
      isStreaming: streaming,
      metadata: const <String, dynamic>{'transport': kHermesTransport},
    );

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  for (final oneWindow in [false, true]) {
    for (final goesAlong in [false, true]) {
      test(
        'a chat told that its messages ${goesAlong ? '' : 'do not '}go along '
        'is held to that, whatever another one ${oneWindow ? 'opened there '
                  'later' : 'in another window'} is told meanwhile',
        () async {
          final gateway = _Gateway();
          final told = <String?, bool>{};
          final answers = <String?, Completer<bool>>{};
          final root = ProviderContainer(
            overrides: [
              openWebUiDatabaseAccessProvider.overrideWithBuild(
                (_, _) => OpenWebUiDatabaseAccessPhase.open,
              ),
              apiServiceProvider.overrideWithValue(null),
              socketServiceProvider.overrideWithValue(null),
              reviewerModeProvider.overrideWithValue(false),
              hermesConfigProvider.overrideWith(_TwoConnections.new),
              hermesApiServiceProvider.overrideWithValue(gateway),
              selectedModelProvider.overrideWith(_HermesModel.new),
              hermesConnectionSwitchPromptProvider.overrideWithValue((
                name, {
                required removed,
                required withoutHistory,
                required chatId,
              }) {
                told[chatId] = !withoutHistory;
                return (answers[chatId] = Completer<bool>()).future;
              }),
            ],
          );
          addTearDown(root.dispose);
          final first = ChatSessionScope.open(root);
          final second = oneWindow ? first : ChatSessionScope.open(root);

          void open(ChatSessionScope scope, String name, ChatMessage message) {
            final chat = Conversation(
              id: 'local:hermes_$name',
              title: name,
              createdAt: DateTime.utc(2026, 7, 14),
              updatedAt: DateTime.utc(2026, 7, 14),
              messages: [message],
              metadata: {
                'hermesSessionId': name,
                kHermesConnectionIdentityMetadataKey:
                    HermesConfigController.connectionIdentityFor(_orchard),
              },
            );
            scope.container
                .read(activeConversationProvider.notifier)
                .set(markNativeHermesConversation(chat));
            scope.container.read(chatMessagesProvider.notifier).setMessages([
              message,
            ]);
          }

          Future<void> asks(ChatSessionScope scope, String name) async {
            open(scope, name, _answer('$name-1', 'Said in $name'));
            final asked = offerHermesConnectionSwitchForMixedChatForTest(
              scope.container,
            );
            await pumpEventQueue();
            check(answers).containsKey('local:hermes_$name');
            // One window can only ask again once this is answered.
            if (oneWindow) {
              answers['local:hermes_$name']!.complete(false);
              await asked;
            }
          }

          Future<void> sends(ChatSessionScope scope, String name) async {
            if (!oneWindow) answers['local:hermes_$name']!.complete(false);
            await pumpEventQueue();
            final next = _answer('$name-2', '', streaming: true);
            open(scope, name, next);
            await dispatchHermesRunFromChatForTest(
              scope.container,
              assistantMessageId: next.id,
              assistantSeed: next,
              input: 'And then?',
              existingMessages: [_answer('$name-1', 'Said in $name')],
            );
          }

          gateway.takes = goesAlong;
          await asks(first, 'tides');
          // Harbour connected again, and it is another build now.
          gateway.takes = !goesAlong;
          await asks(second, 'lamps');
          check(told).deepEquals({
            'local:hermes_tides': goesAlong,
            'local:hermes_lamps': !goesAlong,
          });

          await sends(first, 'tides');
          check(gateway.created).isEmpty();
          check(
            first.container.read(chatMessagesProvider).last.error,
          ).isNotNull();

          await sends(second, 'lamps');
          check(gateway.created).deepEquals([
            if (goesAlong) <String?>[] else ['Said in lamps'],
          ]);
        },
      );
    }
  }
}
