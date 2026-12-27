/// What each kind of chat can be saved as, and the readable file made of a
/// stored one.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_message.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_message_mapper.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

final class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Account extends Notifier<String> {
  @override
  String build() => 'first';

  void use(String id) => state = id;
}

final _account = NotifierProvider<_Account, String>(_Account.new);

const _thinking =
    '<details type="reasoning" done="true" duration="3">\n'
    '<summary>Thought for 3 seconds</summary>\n&gt; Noon, I think.\n</details>';

Conversation _chat({ChatStorageKind? storage, Map<String, dynamic>? metadata}) {
  final chat = Conversation(
    id: 'c1',
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    metadata: metadata ?? const {},
  );
  return storage == null ? chat : withChatStorageProvenance(chat, storage);
}

void main() {
  late AppDatabase onDevice;
  late AppDatabase libreChat;

  setUp(() async {
    final warning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warning,
    );
    onDevice = AppDatabase(NativeDatabase.memory());
    libreChat = AppDatabase(NativeDatabase.memory());
    addTearDown(onDevice.close);
    addTearDown(libreChat.close);
    for (final database in [onDevice, libreChat]) {
      Map<String, dynamic> message(
        String id,
        String role,
        String content, {
        String? parent,
        List<String> children = const [],
      }) => {
        'id': id,
        'parentId': parent,
        'childrenIds': children,
        'role': role,
        'content': content,
        'timestamp': 1,
        if (role == 'assistant') 'model': DirectModelId.encode('shed', 'reed'),
      };
      await database.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: 'c1',
          title: 'Tides',
          createdAt: 1,
          updatedAt: 2,
          blob: {
            'title': 'Tides',
            'history': {
              'currentId': 'a2',
              'messages': {
                'u1': message('u1', 'user', 'When?', children: ['a1', 'a2']),
                'a1': message('a1', 'assistant', 'At ten.', parent: 'u1'),
                'a2': message(
                  'a2',
                  'assistant',
                  '$_thinking\n\nAt noon.',
                  parent: 'u1',
                ),
              },
            },
          },
        ),
        userId: null,
      );
    }
  });

  ProviderContainer container([List<Override> overrides = const []]) {
    final container = ProviderContainer(
      overrides: [
        chatDatabaseRepositoryProvider.overrideWithValue(
          ChatDatabaseRepository(
            openWebUiDatabase: null,
            directLocalDatabase: onDevice,
            libreChatDatabase: libreChat,
          ),
        ),
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        activeConversationProvider.overrideWith(_Active.new),
        modelsProvider.overrideWith(_Models.new),
        directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => LibreChatAccount(
            id: ref.watch(_account),
            server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
            userId: 'me',
          ),
        ),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  for (final storage in [
    ChatStorageKind.directLocal,
    ChatStorageKind.libreChat,
  ]) {
    test('a ${storage.name} chat is saved as it is read, with or without its '
        'thinking', () async {
      Future<String> save({required bool thinking}) => exportReadableChat(
        container(),
        conversation: _chat(storage: storage),
        thinking: thinking,
      );

      const start = '# Tides\n\n## User\n\nWhen?\n\n## Assistant (reed)\n\n';
      check(await save(thinking: true)).equals(
        '$start> **Thought for 3 seconds**\n>\n> Noon, I think.\n\nAt noon.\n',
      );
      check(await save(thinking: false)).equals('${start}At noon.\n');
    });
  }

  // As the mapper stores what a LibreChat server sent.
  for (final (name, text, parts, written) in [
    (
      'a sentence',
      'This model does not support images.',
      const <Map<String, dynamic>>[],
      '',
    ),
    (
      "a sentence and the provider's error",
      'The model provider could not complete this request.\n'
          '{"type":"upstream_model_error","status":400,"message":"No images."}',
      const <Map<String, dynamic>>[],
      '',
    ),
    (
      'an error of its own type',
      '{"type":"token_balance","balance":0,"tokenCost":12,"promptTokens":12}',
      const <Map<String, dynamic>>[],
      '',
    ),
    (
      'an error of a type nobody knows',
      '{"type":"shed_closed"}',
      const <Map<String, dynamic>>[],
      '',
    ),
    (
      'a page',
      '<html><body>502 Bad Gateway</body></html>',
      const <Map<String, dynamic>>[],
      '',
    ),
    (
      'words of the answer and then an error',
      '',
      const [
        {'type': 'text', 'text': 'Low water is at'},
        {'type': 'error', 'error': 'The provider closed the connection.'},
      ],
      'Low water is at\n\n',
    ),
  ]) {
    test('a LibreChat answer that failed leaves out why: $name', () async {
      await libreChat.chatsDao.upsertServerChat(
        rows: LibreChatMessageMapper.chatRows(
          LibreChatConversation(const {
            'conversationId': 'c1',
            'title': 'Tides',
            'createdAt': '2026-12-01T10:00:00.000Z',
            'updatedAt': '2026-12-01T10:00:01.000Z',
          }),
          [
            const LibreChatMessage({
              'messageId': 'u1',
              'conversationId': 'c1',
              'parentMessageId': kLibreChatRootParentId,
              'isCreatedByUser': true,
              'text': 'When?',
              'createdAt': '2026-12-01T10:00:00.000Z',
            }),
            LibreChatMessage({
              'messageId': 'a1',
              'conversationId': 'c1',
              'parentMessageId': 'u1',
              'isCreatedByUser': false,
              'sender': 'Reed',
              'text': text,
              if (parts.isEmpty) 'error': true else 'content': parts,
              'createdAt': '2026-12-01T10:00:01.000Z',
            }),
          ],
        ),
        userId: null,
      );
      final file = await exportReadableChat(
        container(),
        conversation: _chat(storage: ChatStorageKind.libreChat),
      );
      check(file).endsWith(
        '## Assistant (Reed)\n\n$written*This answer failed.*\n',
      );
    });
  }

  test('a LibreChat chat is not handed over once another account is in use, '
      'and a chat of this device is', () {
    final app = container();
    final libre = captureChatExportOwner(
      app,
      _chat(storage: ChatStorageKind.libreChat),
    );
    final device = captureChatExportOwner(
      app,
      _chat(storage: ChatStorageKind.directLocal),
    );
    libre();

    app.read(_account.notifier).use('second');
    check(libre).throws<ChatBranchException>();
    device();
    // Back again, it is that account's own file.
    app.read(_account.notifier).use('first');
    libre();
  });

  test('each kind of chat says what it can be saved as', () {
    final gateway = HermesDesktopApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    addTearDown(gateway.close);
    final server = HermesApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
      ),
    );
    addTearDown(server.close);
    final hermesChat = markNativeHermesConversation(
      _chat(metadata: const {'hermesSessionId': 's1'}),
    );
    for (final (chat, hermes, offer) in [
      (null, null, ChatExportOffer.none),
      // Kept nowhere.
      (_chat(metadata: const {'backend': 'direct'}), null, ChatExportOffer.none),
      (_chat(storage: ChatStorageKind.directLocal), null, ChatExportOffer.readable),
      (_chat(storage: ChatStorageKind.libreChat), null, ChatExportOffer.readable),
      (hermesChat, gateway, ChatExportOffer.hermesBackup),
      (hermesChat, server, ChatExportOffer.hermesNone),
    ]) {
      final app = container([
        hermesApiServiceProvider.overrideWithValue(hermes),
      ]);
      app.read(activeConversationProvider.notifier).set(chat);
      check(app.read(chatExportOfferProvider)).equals(offer);
    }
  });
}
