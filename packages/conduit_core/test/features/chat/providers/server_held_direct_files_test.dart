import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Keeps the files of the first message a new chat is saved with.
final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'account',
          name: 'Home',
          url: 'https://owui.example',
        ),
        workerManager: workers,
      );

  List<Map<String, dynamic>>? saved;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => {
    'filename': '$fileId.png',
    // Open WebUI knows no type of an upload that named none.
    'meta': {'content_type': fileId == 'pennant' ? null : 'image/png'},
  };

  @override
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) async {
    saved = messages.single.files;
    throw StateError('What follows is not looked at here.');
  }
}

final class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

void main() {
  test('a new chat with a model of the server\'s own Direct connection is '
      'saved with its files, but with no bytes', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    final api = _Api(workers);
    final profile = DirectConnectionProfile(
      id: 'quay',
      name: 'Quay',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://provider.example/v1',
    );
    final registry = DirectModelRegistry();
    final model = registry
        .replaceProfileModels(
          profile,
          [DirectRemoteModel(id: 'kettle', name: 'Kettle')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        activeConversationProvider.overrideWith(_NoChat.new),
        apiServiceProvider.overrideWithValue(api),
        selectedModelProvider.overrideWithValue(model),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        selectedTerminalIdProvider.overrideWithValue(null),
        directModelRegistryProvider.overrideWithValue(registry),
        effectiveDirectConnectionProfilesFutureProvider.overrideWith(
          (ref) async => [profile],
        ),
      ],
    );
    addTearDown(container.dispose);

    await sendMessageWithContainer(container, 'Which colours has this flag?', [
      'flag',
      'pennant',
      'data:image/png;base64,iVBORw0KGgo=',
    ]).catchError((Object _) {});

    // The server answers from the message it has saved.
    check([for (final file in api.saved!) (file['type'], file['url'])])
        .deepEquals([('image', 'flag'), ('image', 'pennant')]);
  });
}
