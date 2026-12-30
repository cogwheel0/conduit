@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _NoConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Attached extends AttachedFilesNotifier {
  _Attached(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

final class _Listed extends Models {
  _Listed(this.models);

  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
}

final class _Profiles extends DirectConnectionProfilesController {
  _Profiles(this.profile);

  final DirectConnectionProfile profile;

  @override
  Future<List<DirectConnectionProfile>> build() async => [profile];
}

/// An Open WebUI server whose every file is a picture over any limit.
final class _LargeImageApi extends ApiService {
  _LargeImageApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => {
    'meta': {'content_type': 'image/png'},
  };

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => throw const FileContentTooLargeException();
}

/// Its picture never comes.
final class _SlowImageApi extends _LargeImageApi {
  final asked = Completer<void>();

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) {
    asked.complete();
    return Completer<String>().future;
  }
}

FileUploadState _uploaded(File file, String id, {bool isImage = false}) =>
    FileUploadState(
      file: file,
      fileName: file.uri.pathSegments.last,
      fileSize: 1,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: id,
      isImage: isImage,
    );

ProviderContainer _container(
  List<FileUploadState> files, {
  ApiService? api,
  Model? picked,
  bool readsPictures = true,
}) {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  final profile = DirectConnectionProfile(
    id: 'openrouter',
    name: 'OpenRouter',
    adapterKey: kOpenAiCompatibleAdapterKey,
    baseUrl: kOpenRouterApiBaseUrl,
  );
  final registry = DirectModelRegistry();
  final model = registry.replaceProfileModels(profile, [
    DirectRemoteModel(id: 'vision', isMultimodal: readsPictures),
  ]).single;
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
      activeConversationProvider.overrideWith(_NoConversation.new),
      if (picked == null)
        selectedModelProvider.overrideWithValue(model)
      else
        modelsProvider.overrideWith(() => _Listed([model, picked])),
      reviewerModeProvider.overrideWithValue(false),
      isAuthenticatedProvider2.overrideWithValue(false),
      apiServiceProvider.overrideWithValue(api),
      socketServiceProvider.overrideWithValue(null),
      appDatabaseProvider.overrideWithValue(null),
      directLocalDatabaseProvider.overrideWithValue(db),
      directModelRegistryProvider.overrideWithValue(registry),
      directConnectionProfilesProvider.overrideWith(() => _Profiles(profile)),
      attachedFilesProvider.overrideWith(() => _Attached(files)),
    ],
  );
  addTearDown(container.dispose);
  final now = DateTime.utc(2026, 7, 11);
  container
      .read(activeConversationProvider.notifier)
      .set(
        withChatStorageProvenance(
          Conversation(
            id: 'direct-local:refusals',
            title: 'Tides',
            createdAt: now,
            updatedAt: now,
            model: model.id,
            metadata: const {'backend': 'direct'},
          ),
          ChatStorageKind.directLocal,
        ),
      );
  return container;
}

Matcher _refused(FileRefusal refusal) => throwsA(
  isA<DirectFileRefusedException>().having(
    (error) => error.refusal,
    'refusal',
    refusal,
  ),
);

void main() {
  test('a PDF too large by itself says so, also beside another', () async {
    final directory = await Directory.systemTemp.createTemp(
      'conduit_direct_refusals_',
    );
    addTearDown(() => directory.delete(recursive: true));
    Future<FileUploadState> pdf(String name, int bytes) async {
      final file = File('${directory.path}/$name');
      await file.writeAsString('%PDF-1.4');
      final open = await file.open(mode: FileMode.append);
      await open.truncate(bytes);
      await open.close();
      return _uploaded(file, '$kDirectOpenRouterPdfAttachmentPrefix$name');
    }

    final files = [
      await pdf('small.pdf', kDirectMaxLocalDocumentBytes),
      await pdf('large.pdf', kDirectMaxLocalDocumentBytes + 1),
    ];

    await expectLater(
      sendMessageWithContainer(_container(files), 'Read these', [
        for (final file in files) file.fileId!,
      ]),
      _refused(
        const FileRefusal(
          FileRefusalReason.fileTooLarge,
          name: 'large.pdf',
          limit: 8,
        ),
      ),
    );
  });

  const pdf = '${kDirectOpenRouterPdfAttachmentPrefix}tides';
  Map<String, dynamic> reading(List<String> ids) => {
    kOpenRouterFileAnnotationsMetadataKey: {
      'annotations': [
        {
          'type': 'file',
          'file': {'hash': 'tides', 'name': 'tides.pdf', 'content': <Object>[]},
        },
      ],
      'attachmentIds': ids,
      'profileBinding': 'x' * 43,
      'signature': 'x' * 43,
    },
  };
  for (final (what, source, id, metadata) in [
    ('PDF nobody read', 'direct_openrouter_pdf', pdf, <String, dynamic>{}),
    (
      'PDF its answer\'s reading leaves out',
      'direct_openrouter_pdf',
      pdf,
      reading(['charts']),
    ),
    (
      'PDF whose reading isn\'t from here',
      'direct_openrouter_pdf',
      pdf,
      reading([pdf]),
    ),
    (
      'text that isn\'t from here',
      'direct_local',
      '${kDirectLocalDocumentAttachmentPrefix}tides',
      <String, dynamic>{},
    ),
  ]) {
    test('a question with a $what is not answered again, and its answer '
        'stays', () async {
      final container = _container(const []);
      final now = DateTime.utc(2026);
      final asked = [
        ChatMessage(
          id: 'question',
          role: 'user',
          content: 'Read this',
          timestamp: now,
          files: [
            {'type': 'file', 'source': source, 'url': id, 'name': 'tides'},
          ],
        ),
        ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'Half an answer',
          timestamp: now,
          metadata: {
            'parentId': 'question',
            'transport': 'direct',
            ...metadata,
          },
        ),
      ];
      final chat = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(chat.copyWith(messages: asked));
      await expectLater(
        regenerateHistoricalMessageById(container, 'answer'),
        _refused(const FileRefusal(FileRefusalReason.notRegenerated)),
      );
      final answer = container.read(chatMessagesProvider).last;
      expect(answer.content, 'Half an answer');
      expect(answer.versions, isEmpty);
    });
  }

  test('a document on a server was attached for another model', () {
    final files = [_uploaded(File('/tides.txt'), 'server-file')];
    return expectLater(
      sendMessageWithContainer(_container(files), 'Read this', const [
        'server-file',
      ]),
      _refused(
        const FileRefusal(
          FileRefusalReason.attachedForAnotherModel,
          name: 'tides.txt',
        ),
      ),
    );
  });

  test('a server\'s picture over the limit is too large, not unreadable', () {
    final files = [
      _uploaded(File('/tides.png'), 'server-image', isImage: true),
    ];
    return expectLater(
      sendMessageWithContainer(
        _container(files, api: _LargeImageApi()),
        'What is this?',
        const ['server-image'],
      ),
      _refused(
        const FileRefusal(
          FileRefusalReason.fileTooLarge,
          name: 'tides.png',
          limit: 20,
        ),
      ),
    );
  });

  // The composer keeps the words of a refused message until it hears that the
  // turn is in the chat: a message is in one of the two places, never in both.
  const picture = 'data:image/png;base64,AAAA';
  for (final (what, id, reads, reason, inChat) in [
    (
      'a picture for a model that reads none',
      picture,
      false,
      FileRefusalReason.modelReadsNoImages,
      false,
    ),
    (
      'a server\'s picture for a model that reads none',
      'server-image',
      false,
      FileRefusalReason.modelReadsNoImages,
      false,
    ),
    (
      'a picture its server shows to be too large',
      'server-image',
      true,
      FileRefusalReason.fileTooLarge,
      true,
    ),
  ]) {
    test('$what is refused ${inChat ? 'in the chat' : 'before it shows'}, '
        'and the composer is told so', () async {
      final container = _container(
        [_uploaded(File('/tides.png'), id, isImage: true)],
        api: _LargeImageApi(),
        readsPictures: reads,
      );
      final steps = <String>[];
      await expectLater(
        durableSend(
          container,
          'What is this?',
          [id],
          onAssistantPlaceholderCreated: (_) => steps.add('shown'),
          onTurnStarted: () => steps.add('in the chat'),
        ),
        throwsA(
          isA<DirectFileRefusedException>().having(
            (error) => error.refusal.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(steps, inChat ? ['shown', 'in the chat'] : isEmpty);
      final messages = container.read(chatMessagesProvider);
      expect(
        messages.map((message) => message.role),
        inChat ? ['user', 'assistant'] : isEmpty,
      );
      expect(messages.lastOrNull?.error, inChat ? isNotNull : isNull);
    });
  }

  test('a message stopped while its picture is read stands in the chat, and the '
      'composer is told so', () async {
    final api = _SlowImageApi();
    final container = _container([
      _uploaded(File('/tides.png'), 'server-image', isImage: true),
    ], api: api);
    final steps = <String>[];
    final sent = durableSend(
      container,
      'What is this?',
      ['server-image'],
      onAssistantPlaceholderCreated: (_) => steps.add('shown'),
      onTurnStarted: () => steps.add('in the chat'),
    );
    await api.asked.future;
    expect(steps, ['shown']);
    container.read(stopGenerationProvider)();
    await sent;
    expect(steps, ['shown', 'in the chat']);
    final messages = container.read(chatMessagesProvider);
    expect(messages.map((message) => message.role), ['user', 'assistant']);
    expect(messages.last.isStreaming, isFalse);
  });

  // The picker offers every model in every chat: the refusal has to say why,
  // and to leave the chat as it is.
  final now = DateTime.utc(2026, 7, 11);
  const server = Model(id: 'server-model', name: 'Server model');
  final transcript = [
    ChatMessage(
      id: 'question',
      role: 'user',
      content: 'When is low tide?',
      timestamp: now,
    ),
    ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: 'At noon.',
      timestamp: now,
      model: 'direct:openrouter:vision',
    ),
  ];
  for (final (what, turn)
      in <(String, Future<Object?> Function(ProviderContainer))>[
        ('Send', (c) => durableSend(c, 'And high tide?', null)),
        (
          'the send it hands over to',
          (c) => sendMessageWithContainer(c, 'And?', null),
        ),
        (
          'Edit',
          (c) => resendEditedUserMessage(
            c,
            messageId: 'question',
            newText: 'When is high tide?',
          ),
        ),
        ('Regenerate', (c) => regenerateHistoricalMessageById(c, 'answer')),
      ]) {
    test('$what with a server\'s model in a chat kept on the device says why '
        'and changes nothing', () async {
      final container = _container(
        const [],
        api: _LargeImageApi(),
        picked: server,
      );
      container.read(chatMessagesProvider.notifier).setMessages(transcript);
      await container.read(modelsProvider.future);
      applyChatModelPick(
        container,
        server,
        target: captureChatModelPickTarget(container),
      );
      expect(container.read(selectedModelProvider), server);

      await expectLater(
        turn(container),
        throwsA(
          isA<ChatBackendNotReadyException>().having(
            (error) => error.reason,
            'reason',
            ChatBackendNotReady.directChatOtherModel,
          ),
        ),
      );
      expect(container.read(chatMessagesProvider), transcript);
    });
  }
}
