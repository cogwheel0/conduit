import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show startNewChat;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show AsyncData;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

final class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [
    Folder(id: 'folder-kiln', name: 'Kiln'),
  ];

  void delete() => state = const AsyncData([]);
}

/// The server, where a test has one.
_FileInfo? _api;

/// Says a file is a picture, once [answer] completes.
final class _FileInfo extends ApiService {
  _FileInfo()
    : super(
        serverConfig: const ServerConfig(
          id: 'kiln',
          name: 'Kiln',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );

  final asked = Completer<void>();
  final answer = Completer<void>();

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    Object? authSnapshot,
    Object? cancelToken,
  }) async {
    asked.complete();
    await answer.future;
    return const {
      'id': 'glaze-chart',
      'meta': {'content_type': 'image/png'},
    };
  }
}

void main() {
  late CoreRuntime runtime;
  late TurnsService turns;

  setUp(() async {
    final home = Directory.systemTemp.createTempSync('open-chat-draft');
    addTearDown(() => home.deleteSync(recursive: true));
    runtime = await startTestCore(
      home,
      overrides: [
        foldersProvider.overrideWith(_Folders.new),
        apiServiceProvider.overrideWith((ref) => _api),
        // An account whose folders can be read.
        ...openWebUiStorageOpenOverrides(),
      ],
    );
    addTearDown(runtime.dispose);
    turns = TurnsService(runtime.container, EventBus(), followsAppChat: true);
    addTearDown(turns.dispose);
  });

  // Two blank drafts have no chat id to tell them apart.
  for (final reads in [false, true]) {
    test(
      'a message sent in a blank draft is not sent from the next one, nor '
      'leaves it its folder${reads ? ', begun while its file is read' : ''}',
      () async {
        final file = _api = reads ? _FileInfo() : null;
        runtime.container.invalidate(apiServiceProvider);
        addTearDown(() => _api = null);
        final app = runtime.container;
        final provider = await ScriptedOpenAi.start();
        addTearDown(provider.close);
        final direct = DirectService(app);
        await direct.setPreferred(preferred: true);
        await direct.setHistory(localOnly: true);
        final saved = await direct.save(
          DirectConnectionEdit(
            name: 'Scripted',
            kind: DirectKind.openai,
            baseUrl: provider.baseUrl,
            manualModelIds: const <String>['scripted-model'],
          ),
        );
        final model = DirectModelId.encode(
          saved.connections.single.id,
          'scripted-model',
        );

        final refused =
            check(
              turns.send(
                SendTurn(
                  text: 'Which clay is safest?',
                  openChat: true,
                  model: model,
                  folderId: 'folder-kiln',
                  fileIds: [if (reads) 'glaze-chart'],
                ),
              ),
            ).throws<RpcError>(
              (it) =>
                  it.has((e) => e.args['reason'], 'reason').equals('closed'),
            );
        await file?.asked.future;
        startNewChat(
          app,
          modelForNewConversation: Model(id: model, name: 'Scripted'),
        );
        file?.answer.complete();
        await refused;
        check(app.read(activeConversationProvider)).isNull();
        check(app.read(pendingFolderIdProvider)).isNull();
      },
    );
  }

  test('a temporary chat opened again is in its folder until that is deleted',
      () async {
    turns.temporary.replace(
      'local:kiln-notes',
      <ChatMessage>[
        ChatMessage(
          id: 'kiln-q',
          role: 'user',
          content: 'How hot is cone 6?',
          timestamp: DateTime.utc(2026, 12, 12),
        ),
      ],
      chat: Conversation(
        id: 'local:kiln-notes',
        title: '',
        createdAt: DateTime.utc(2026, 12, 12),
        updatedAt: DateTime.utc(2026, 12, 12),
        folderId: 'folder-kiln',
      ),
    );
    Future<String?> folder() async =>
        (await turns.readChat('local:kiln-notes')).folderId;

    final folders =
        runtime.container.read(foldersProvider.notifier) as _Folders;
    check(await folder()).equals('folder-kiln');
    folders.delete();
    check(await folder()).isNull();

    // A folder nobody can read is not gone.
    await runtime.container
        .read(appDatabaseProvider)!
        .customStatement('DROP TABLE folders');
    check(await folder()).equals('folder-kiln');
  });
}
