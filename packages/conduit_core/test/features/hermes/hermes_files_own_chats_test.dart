import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _FixedHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
    sessionKey: 'memory',
  );

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

/// A Hermes over Responses that records what each turn asked and answers at
/// once.
final class _AnsweringHermes extends HermesApiService {
  _AnsweringHermes()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final inputs = <HermesChatInput>[];

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    inputs.add(input);
    return HermesResponseStream(
      events: Stream<HermesRunEvent>.fromIterable(const [HermesRunDone()]),
      sessionId: 'session-1',
    );
  }
}

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

final class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model build() => model;
}

final class _NoWebSearch extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImageGeneration extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoCodeInterpreter extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoTemporaryChat extends TemporaryChatEnabled {
  @override
  bool build() => false;
}

/// Answers no request: nothing here reaches a server.
final class _NoNetwork implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => throw DioException.connectionError(
    requestOptions: options,
    reason: 'no network in this test',
  );

  @override
  void close({bool force = false}) {}
}

ApiService _signedInApi() {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'synthetic-server',
      name: 'Synthetic',
      url: 'https://owui.example',
    ),
    workerManager: WorkerManager(),
  );
  api.dio
    ..httpClientAdapter = _NoNetwork()
    ..interceptors.clear();
  return api;
}

const _owuiChatId = 'synthetic-owui-chat';
final _image = 'data:image/png;base64,${base64Encode([1, 2, 3])}';

Conversation _owuiChat({List<ChatMessage> messages = const []}) => Conversation(
  id: _owuiChatId,
  title: 'Synthetic chat',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  messages: messages,
);

FileUploadState _imageState() => FileUploadState(
  file: File('/synthetic/tray/chart.png'),
  fileName: 'chart.png',
  fileSize: 3,
  progress: 1,
  status: FileUploadStatus.completed,
  fileId: _image,
  isImage: true,
  base64DataUrl: _image,
);

/// A stored Open WebUI exchange whose question carries a Hermes picture,
/// as the phone stored them before this rule.
List<ChatMessage> _storedHermesExchange() => [
  ChatMessage(
    id: 'user-1',
    role: 'user',
    content: 'What does the chart show?',
    timestamp: DateTime.utc(2026),
    model: hermesSyntheticModel().id,
    attachmentIds: [_image],
    files: [
      {
        'type': 'image',
        'source': 'hermes_inline',
        'url': _image,
        'name': 'chart.png',
      },
    ],
    metadata: const {
      'parentId': null,
      'childrenIds': ['assistant-1'],
    },
  ),
  ChatMessage(
    id: 'assistant-1',
    role: 'assistant',
    content: 'A rising line.',
    timestamp: DateTime.utc(2026),
    model: hermesSyntheticModel().id,
    metadata: const {
      'parentId': 'user-1',
      'childrenIds': <String>[],
      'transport': 'hermesRun',
    },
  ),
];

Future<({ProviderContainer container, AppDatabase db, _AnsweringHermes hermes})>
_setUp({
  required Conversation? active,
  Model? model,
  List<FileUploadState> tray = const [],
}) async {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  if (active != null && !active.id.startsWith('local:')) {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: active.id,
            title: active.title,
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
  }
  final hermes = _AnsweringHermes();
  final container = ProviderContainer(
    overrides: [
      openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
      appDatabaseProvider.overrideWith((ref) => db),
      apiServiceProvider.overrideWithValue(_signedInApi()),
      isAuthenticatedProvider2.overrideWithValue(true),
      socketServiceProvider.overrideWithValue(null),
      activeConversationProvider.overrideWith(() => _Active(active)),
      hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
      hermesApiServiceProvider.overrideWithValue(hermes),
      hermesCapabilitiesProvider.overrideWith(
        (ref) async => const HermesCapabilities(inputImages: true),
      ),
      selectedModelProvider.overrideWith(
        () => _Selected(model ?? hermesSyntheticModel()),
      ),
      reviewerModeProvider.overrideWithValue(false),
      temporaryChatEnabledProvider.overrideWith(_NoTemporaryChat.new),
      attachedFilesProvider.overrideWith(() => _Tray(tray)),
      webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
      imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
      codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
    ],
  );
  addTearDown(container.dispose);
  container.read(hermesConfigProvider);
  await container.read(hermesCapabilitiesProvider.future);
  if (active != null && active.messages.isNotEmpty) {
    container.read(chatMessagesProvider.notifier).setMessages(active.messages);
  }
  return (container: container, db: db, hermes: hermes);
}

/// Everything the database holds for the Open WebUI chat: its messages and
/// the outbox operations its push reads.
Future<String> _storedForPush(AppDatabase db) async => [
  for (final row in await db.select(db.messages).get()) row.payload,
  for (final op in await db.outboxDao.pendingForChat(_owuiChatId)) op.payload,
].join('\n');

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

  test('a Hermes model takes files only in its own chats', () {
    check(hermesFilesAllowedInChat(null)).isTrue();
    check(hermesFilesAllowedInChat('${kHermesSessionConversationIdPrefix}s1'))
        .isTrue();
    check(hermesFilesAllowedInChat(_owuiChatId)).isFalse();
    check(hermesFilesAllowedInChat('local:synthetic-temporary')).isFalse();
  });

  // Which refusal it is decides what the user is told.
  test('the two refusals are told apart', () {
    final prepared = markHermesFile(_imageState());
    Subject<HermesFilesRefusal> refusal(void Function() send) =>
        check(send)
            .throws<HermesFilesRefusedException>()
            .has((e) => e.reason, 'reason');

    refusal(
      () => ensureHermesFilesStayInHermesChats(
        toHermes: true,
        chatId: _owuiChatId,
        attachmentIds: [_image],
        states: [prepared],
      ),
    ).equals(HermesFilesRefusal.notItsOwnChat);
    refusal(
      () => ensureHermesFilesStayInHermesChats(
        toHermes: false,
        chatId: '${kHermesSessionConversationIdPrefix}s1',
        attachmentIds: [_image],
        states: [prepared],
      ),
    ).equals(HermesFilesRefusal.notAHermesModel);
    check(
      const HermesFilesRefusedException(HermesFilesRefusal.notAHermesModel)
          .toString(),
    ).equals(kHermesFilesOnlyForHermesModelsMessage);
  });

  // An Open WebUI chat is pushed to its server with its messages' files: a
  // picture sent to Hermes there went with it, data URL and all.
  test(
    'a Hermes send with a file in an Open WebUI chat stores none of it',
    () async {
      final rig = await _setUp(active: _owuiChat(), tray: [_imageState()]);

      Object? refused;
      try {
        await durableSend(rig.container, 'What does the chart show?', [_image]);
      } catch (error) {
        refused = error;
      }

      check(await _storedForPush(rig.db)).not((it) => it.contains('data:'));
      check(rig.hermes.inputs).isEmpty();
      check(refused)
          .isA<HermesFilesRefusedException>()
          .has((e) => e.reason, 'reason')
          .equals(HermesFilesRefusal.notItsOwnChat);
      check(rig.container.read(chatMessagesProvider)).isEmpty();
    },
  );

  // A file taken for Hermes goes to Hermes or nowhere: a switch to another
  // model before the send does not take it to Open WebUI.
  test('a file attached for Hermes is not sent to another model', () async {
    final state = markHermesFile(_imageState());
    final rig = await _setUp(
      active: _owuiChat(),
      model: const Model(id: 'synthetic-owui-model', name: 'Synthetic'),
      tray: [state],
    );

    Object? refused;
    try {
      await durableSend(
        rig.container,
        'What does the chart show?',
        [_image],
        attachmentStates: [state],
      );
    } catch (error) {
      refused = error;
    }

    check(await _storedForPush(rig.db)).not((it) => it.contains('data:'));
    check(refused)
        .isA<HermesFilesRefusedException>()
        .has((e) => e.reason, 'reason')
        .equals(HermesFilesRefusal.notAHermesModel);
  });

  // Hermes's own chat still takes them.
  test('a Hermes chat of its own still takes files', () async {
    final rig = await _setUp(active: null, tray: [_imageState()]);

    await durableSend(rig.container, 'What does the chart show?', [_image]);

    final asked = rig.hermes.inputs.single as HermesMultimodalChatInput;
    check(asked.parts.whereType<HermesInputImagePart>()).length.equals(1);
    check(rig.container.read(activeConversationProvider)?.id)
        .isNotNull()
        .startsWith(kHermesSessionConversationIdPrefix);

    await durableSend(rig.container, 'And this one?', [_image]);
    check(rig.hermes.inputs).length.equals(2);
  });

  test('a picture added in another chat for a Direct model is not sent to '
      'Hermes', () async {
    final picture = _imageState()..leftIn = 'direct-chat';
    final rig = await _setUp(active: null, tray: [picture]);

    await check(durableSend(rig.container, 'What does it show?', [_image]))
        .throws<OtherModelFileException>();
    check(rig.hermes.inputs).isEmpty();
  });

  // A refused edit leaves the transcript as it was: the check before the cut
  // and the send's own read the same files. Here the stored picture is also
  // in the tray, taken for Hermes, and the edit goes to an Open WebUI model.
  test('an edit refused for a file taken for Hermes cuts nothing', () async {
    final rig = await _setUp(
      active: _owuiChat(messages: _storedHermesExchange()),
      model: const Model(id: 'synthetic-owui-model', name: 'Synthetic'),
      tray: [markHermesFile(_imageState())],
    );

    await check(
      resendEditedUserMessage(
        rig.container,
        messageId: 'user-1',
        newText: 'What does the chart show now?',
      ),
    ).throws<HermesFilesRefusedException>(
      (it) => it
          .has((e) => e.reason, 'reason')
          .equals(HermesFilesRefusal.notAHermesModel),
    );

    check(rig.container.read(chatMessagesProvider).map((m) => m.id))
        .deepEquals(['user-1', 'assistant-1']);
    check(await _storedForPush(rig.db)).not((it) => it.contains('data:'));
  });

  // A picture stored in an Open WebUI chat before this rule is not sent on
  // to Hermes again by an edit, which would also store it again in a new
  // message: the edit is refused before the transcript is cut.
  test(
    'editing a stored Hermes picture in an Open WebUI chat is refused',
    () async {
      final rig = await _setUp(
        active: _owuiChat(messages: _storedHermesExchange()),
      );

      await check(
        resendEditedUserMessage(
          rig.container,
          messageId: 'user-1',
          newText: 'What does the chart show now?',
        ),
      ).throws<HermesFilesRefusedException>(
        (it) => it
            .has((e) => e.reason, 'reason')
            .equals(HermesFilesRefusal.notItsOwnChat),
      );

      check(rig.hermes.inputs).isEmpty();
      check(await _storedForPush(rig.db)).not((it) => it.contains('data:'));
      check(rig.container.read(chatMessagesProvider).map((m) => m.id))
          .deepEquals(['user-1', 'assistant-1']);
    },
  );
}
