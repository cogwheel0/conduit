import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show chooseModelByHand;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

/// Takes every turn, to answer it later.
final class _Web implements HttpClientAdapter {
  int turns = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final turn = options.path.endsWith('/chat/completions');
    if (turn) turns++;
    return ResponseBody.fromString(
      jsonEncode(turn ? {'status': true, 'task_id': 'task'} : const {}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(serverConfig: _server, workerManager: workers);

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};
}

final class _Socket extends SocketService {
  _Socket() : super(serverConfig: _server);

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket';
}

final class _Listed extends Models {
  _Listed(this.models);
  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
}

final class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

DirectConnectionProfile _profile(String id) => DirectConnectionProfile(
  id: id,
  name: id,
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: 'https://$id.example/v1',
);

ChatConnectionNote _on(String id) => ChatConnectionNote(
  modelId: 'shared',
  profileId: id,
  address: ChatConnectionNote.hashAddress(_profile(id).baseUrl),
);

void main() {
  for (final again in [false, true]) {
    for (final (what, second, live, kept) in [
      ('a turn refused before it left', true, false, false),
      ('one the server took', true, true, true),
      ('one of the account\'s own model', false, true, true),
    ]) {
      test(
        '$what${again ? ', asked for again,' : ''} '
        '${kept ? 'says who answers now' : 'leaves the chat\'s note'}',
        () async {
          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);
          final workers = WorkerManager();
          addTearDown(workers.dispose);
          final web = _Web();
          final api = _Api(workers);
          api.dio
            ..httpClientAdapter = web
            ..interceptors.clear();
          final registry = DirectModelRegistry();
          final model = second
              ? registry
                    .replaceProfileModels(
                      _profile('second'),
                      [DirectRemoteModel(id: 'shared')],
                      source: DirectModelSource.openWebUi,
                      openWebUiUrlIndex: 0,
                    )
                    .single
              : const Model(id: 'shared', name: 'Shared');
          final at = DateTime.utc(2026);
          final chat = withChatStorageProvenance(
            Conversation(
              id: 'chat',
              title: 'Birds',
              createdAt: at,
              updatedAt: at,
              model: 'shared',
              messages: [
                ChatMessage(
                  id: 'q',
                  role: 'user',
                  content: 'Any?',
                  timestamp: at,
                ),
              ],
            ),
            ChatStorageKind.openWebUi,
          );
          await db.chatsDao.upsertEnvelopeStub(
            id: 'chat',
            title: 'Birds',
            createdAt: 1,
            updatedAt: 1,
          );
          final session = Object();
          final container = ProviderContainer(
            overrides: [
              ...openWebUiStorageOpenOverrides(database: db),
              isAuthenticatedProvider2.overrideWithValue(true),
              isAuthLoadingProvider2.overrideWithValue(false),
              authStatusProvider.overrideWithValue(AuthStatus.authenticated),
              authTokenProvider3.overrideWithValue('token'),
              activeServerProvider.overrideWith((ref) async => _server),
              openWebUiAuthSessionEpochProvider.overrideWithValue(session),
              activeConversationProvider.overrideWith(_Open.new),
              apiServiceProvider.overrideWithValue(api),
              defaultModelProvider.overrideWith((ref) async => model),
              modelsProvider.overrideWith(() => _Listed([model])),
              reviewerModeProvider.overrideWithValue(false),
              socketServiceProvider.overrideWithValue(live ? _Socket() : null),
              webSearchAvailableProvider.overrideWithValue(false),
              imageGenerationAvailableProvider.overrideWithValue(false),
              selectedTerminalIdProvider.overrideWithValue(null),
              directModelRegistryProvider.overrideWithValue(registry),
              effectiveDirectConnectionProfilesFutureProvider.overrideWith(
                (ref) async => [_profile('second')],
              ),
            ],
          );
          addTearDown(container.dispose);
          await container.read(activeServerProvider.future);
          container
            ..read(openWebUiCertifiedDatabaseServerProvider.notifier)
                .set(_server.id)
            ..listen(chatMessagesProvider, (_, _) {});
          await pumpEventQueue();
          container.read(activeConversationProvider.notifier).set(chat);
          final notes = container.read(chatConnectionNotesProvider.notifier);
          await notes.put(db, 'chat', [_on('first')]);
          await pumpEventQueue();
          chooseModelByHand(container, model);

          await (again
                  ? regenerateMessage(container, 'Any?', null)
                  : sendMessageWithContainer(container, 'More?', null))
              .catchError((Object _) {});
          await pumpEventQueue();

          check(web.turns).equals(kept ? 1 : 0);
          check(notes.allOf('chat').values).deepEquals([
            !kept
                ? _on('first')
                : second
                ? _on('second')
                : const ChatConnectionNote.account('shared'),
          ]);
        },
      );
    }
  }
}
