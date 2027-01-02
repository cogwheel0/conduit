import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show DirectChatInputException, DirectFileRefusedException;
import 'package:conduit_core/features/direct_connections/services/openrouter_image_route.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel;
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/account_change_chats.dart' show asToldTo;
import 'package:conduit_core/providers/account_change_reset.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountChangeStopRepliesProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show OrderingTerm, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

part 'direct_send_changed_meanwhile_cases.dart';
part 'direct_send_first_waits_cases.dart';
part 'direct_send_upload_held_cases.dart';

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _FixedProfiles extends DirectConnectionProfilesController {
  _FixedProfiles(this.profile);

  final DirectConnectionProfile profile;

  @override
  Future<List<DirectConnectionProfile>> build() async => [profile];
}

/// A provider whose reply streams until the test ends it, as one does while
/// a tool approval holds it open.
base class _WaitingAdapter implements DirectProviderAdapter {
  StreamController<DirectStreamEvent> events =
      StreamController<DirectStreamEvent>();
  Completer<void> done = Completer<void>();
  final requests = <DirectCompletionRequest>[];
  final addresses = <String>[];
  var runs = 0;

  /// Completes when the current reply is asked for.
  Completer<void> asked = Completer<void>();

  /// What it lists once the test lets it.
  Completer<List<DirectRemoteModel>>? listing;

  void prepareNextRun() {
    events = StreamController<DirectStreamEvent>();
    done = Completer<void>();
    asked = Completer<void>();
  }

  _WaitingAdapter({this.key = kOllamaAdapterKey});

  @override
  final String key;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => await listing?.future ?? const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    runs++;
    requests.add(request);
    addresses.add(profile.baseUrl);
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

/// OpenRouter whose default image model takes [takes] pictures.
final class _ImageModelAdapter extends _WaitingAdapter
    implements OpenRouterImageInputs {
  _ImageModelAdapter(this.takes) : super(key: kOpenAiCompatibleAdapterKey);

  final int takes;
  var listed = 0;

  @override
  Future<Map<String, int>> openRouterImageLimits(
    DirectConnectionProfile profile,
  ) async {
    listed++;
    return {openRouterImageModel(null): takes};
  }
}

final class _NoWebSearch extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImageGeneration extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _ImageGeneration extends ImageGenerationEnabledNotifier {
  _ImageGeneration({required this.on});

  final bool on;

  @override
  bool build() => on;
}

final class _NoCodeInterpreter extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}

/// An Open WebUI account that keeps the Direct chats' history.
typedef _Account = ({
  ApiService api,
  AppDatabase store,
  Future<Map<String, dynamic>> permissions,
});

/// A container whose selected model is a Direct one answered by [adapter].
ProviderContainer _directContainer(
  _WaitingAdapter adapter, {
  List<FileUploadState> tray = const [],
  Future<List<int>> Function()? trustKey,
  _Account? account,
  Future<void>? upload,
  bool drawsOnOpenRouter = false,
  ChatMessagesNotifier Function()? messages,
  void Function()? onQueueGoes,
}) {
  final profile = DirectConnectionProfile(
    id: 'profile-one',
    name: 'Local provider',
    adapterKey: adapter.key,
    baseUrl: drawsOnOpenRouter
        ? 'https://openrouter.ai/api/v1'
        : 'http://localhost:11434',
  );
  final models = DirectModelRegistry();
  final model = models.replaceProfileModels(profile, [
    DirectRemoteModel(id: 'model-one', isMultimodal: true),
  ]).single;
  final container = ProviderContainer(
    overrides: [
      openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
      directLocalDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      apiServiceProvider.overrideWithValue(account?.api),
      if (account != null) ...[
        appDatabaseProvider.overrideWithValue(account.store),
        syncEngineProvider.overrideWith(
          () => _RemapSyncEngine(IdRemapper(account.store), upload),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'heron',
            username: 'heron',
            email: 'heron@example.test',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) => account.permissions),
        directHistoryPolicyProvider.overrideWith(_SyncWithOpenWebUiPolicy.new),
      ],
      socketServiceProvider.overrideWithValue(null),
      if (messages != null) chatMessagesProvider.overrideWith(messages),
      if (onQueueGoes != null)
        chatDraftQueueSendProvider.overrideWithValue((
          ref,
          text,
          fileIds, {
          required attachmentStates,
          toolIds,
          contextAttachments,
          onAssistantPlaceholderCreated,
          onCommitted,
          agreed,
          askedBy,
          kept,
        }) {
          onQueueGoes();
          return durableSend(
            ref,
            text,
            fileIds,
            onCommitted: onCommitted,
            sent: kept,
          );
        }),
      selectedModelProvider.overrideWith(() => _FixedSelectedModel(model)),
      reviewerModeProvider.overrideWithValue(false),
      directConnectionProfilesProvider.overrideWith(
        () => _FixedProfiles(profile),
      ),
      directModelRegistryProvider.overrideWithValue(models),
      directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
      directProviderAdapterRegistryProvider.overrideWithValue(
        DirectProviderAdapterRegistry([adapter]),
      ),
      attachedFilesProvider.overrideWith(() => _Tray(tray)),
      if (trustKey != null)
        directDeviceTrustKeyProvider.overrideWith((ref) => trustKey()),
      webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
      imageGenerationEnabledProvider.overrideWith(
        () => _ImageGeneration(on: drawsOnOpenRouter),
      ),
      codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

final class _FixedSelectedModel extends SelectedModel {
  _FixedSelectedModel(this.model);

  final Model model;

  @override
  Model? build() => model;
}

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

final class _RemapSyncEngine extends SyncEngine {
  _RemapSyncEngine(this.remapper, [this.upload]);

  final IdRemapper remapper;
  final Future<void>? upload;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => remapper.remapEvents;

  @override
  Future<void> drainNowForDatabase(AppDatabase _) async => upload;
}

final class _SyncWithOpenWebUiPolicy extends DirectHistoryPolicyController {
  @override
  DirectHistoryPolicy build() => DirectHistoryPolicy.syncWithOpenWebUI;
}

bool _answering(ProviderContainer container, Conversation chat) =>
    conversationIsAmong(chat, container.read(answeringChatIdsProvider));

void main() {
  // Many short apps follow each other here, each with stores of its own.
  late bool warned;
  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  // A Direct send, like a Hermes one, returns only when its reply ends. The
  // composer kept the sent words until then, through any tool approval.
  test('a Direct send says its turn started while the reply runs', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);

    final steps = <String>[];
    var sent = false;
    final send = durableSend(
      container,
      'Summarize the synthetic notes',
      null,
      onAssistantPlaceholderCreated: (_) => steps.add('placeholder'),
      onTurnStarted: () => steps.add('started'),
    ).whenComplete(() => sent = true);
    await adapter.asked.future;

    check(adapter.runs).equals(1);
    check(steps).deepEquals(['placeholder', 'started']);
    check(sent).isFalse();
    // The chat list spins the chat, kept on this device, while it answers.
    final chat = container.read(activeConversationProvider)!;
    check(isDirectLocalConversation(chat)).isTrue();
    check(_answering(container, chat)).isTrue();

    adapter.events
      ..add(const DirectContentDelta('Done.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await send;
    check(steps).deepEquals(['placeholder', 'started']);
    check(_answering(container, chat)).isFalse();
  });

  test('a queued message goes with the names as the model selected by then '
      'reads them', () async {
    const marked = r'Is <@M:tide|Tide> right, and <$sk1|Tidy>?';
    const named = r'Is @Tide right, and $Tidy?';
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);
    final direct = container.read(selectedModelProvider)!;
    final selected = container.read(selectedModelProvider.notifier);
    for (final (model, goes) in [
      (direct, named),
      (hermesSyntheticModel(), named),
      (const Model(id: 'model-1', name: 'Model 1'), marked),
    ]) {
      selected.set(model);
      check(because: model.id, queuedTextNow(container, marked)).equals(goes);
    }

    selected.set(direct);
    final send = container.read(chatDraftQueueSendProvider)(
      container,
      marked,
      null,
      attachmentStates: const [],
    );
    await adapter.asked.future;
    check(openRouterLatestWords(adapter.requests.single.messages))
        .equals(named);
    adapter.events.add(const DirectStreamDone());
    await adapter.finish();
    await send;

    // The open chat's own model, whatever is selected.
    final now = DateTime.utc(2026);
    selected.set(const Model(id: 'model-1', name: 'Model 1'));
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'local:tides',
            title: 'Tides',
            model: direct.id,
            createdAt: now,
            updatedAt: now,
            metadata: const {'backend': 'direct'},
          ),
        );
    check(queuedTextNow(container, marked)).equals(named);
  });

  group('while it is prepared,', _changedMeanwhileCases);
  group('before it is prepared,', _firstWaitsCases);
  group('while the chat is uploaded,', _uploadHeldCases);

  ({
    ProviderContainer container,
    AppDatabase store,
    Completer<Map<String, dynamic>> permissions,
  })
  inAccount(_WaitingAdapter adapter) {
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    final permissions = Completer<Map<String, dynamic>>();
    final container = _directContainer(
      adapter,
      account: (
        api: ApiService(
          serverConfig: const ServerConfig(
            id: 'harbour',
            name: 'Harbour',
            url: 'https://harbour.example.test',
          ),
          workerManager: WorkerManager(),
        ),
        store: store,
        permissions: permissions.future,
      ),
    );
    container.listen(temporaryChatEnforcedProvider, (_, _) {});
    return (container: container, store: store, permissions: permissions);
  }

  Map<String, dynamic> rights({required bool enforced}) => {
    'chat': {'temporary': true, 'temporary_enforced': enforced},
  };

  for (final enforced in [true, false]) {
    test('a Direct chat kept in the account waits to hear whether it may be: '
        '${enforced ? 'it is a temporary one' : 'it is stored'}', () async {
      final adapter = _WaitingAdapter();
      final (:container, :store, :permissions) = inAccount(adapter);
      final send = durableSend(container, 'Any egrets?', null);
      await pumpEventQueue();
      check(container.read(chatMessagesProvider)).isNotEmpty();
      check(await store.select(store.messages).get()).isEmpty();

      permissions.complete(rights(enforced: enforced));
      await adapter.asked.future;
      check((await store.select(store.messages).get()).isEmpty)
          .equals(enforced);

      adapter.events.add(const DirectStreamDone());
      await adapter.finish();
      await send;
      check((await store.select(store.chats).get()).isEmpty).equals(enforced);
    });
  }

  // Left while it waits for the account's rights, a message goes the way it
  // goes with those known: kept in its own chat, and no longer on screen.
  final other = withChatStorageProvenance(
    Conversation(
      id: 'other',
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
    ChatStorageKind.openWebUi,
  );
  for (final (how, open, leave) in [
    ('New Chat', null, (ProviderContainer c) => startNewChat(c)),
    (
      'Stop and another chat',
      'other',
      (ProviderContainer c) {
        c.read(stopGenerationProvider)();
        c.read(activeConversationProvider.notifier).set(other);
      },
    ),
  ]) {
    for (final waits in [true, false]) {
      for (final enforced in [true, false]) {
        test('$how ${waits ? 'while the account is asked' : 'right after'} '
            'leaves a Direct message '
            '${enforced ? 'nowhere' : 'stopped, in its own chat'}', () async {
          final adapter = _WaitingAdapter();
          final (:container, :store, :permissions) = inAccount(adapter);
          if (!waits) {
            permissions.complete(rights(enforced: enforced));
            await container.read(userPermissionsProvider.future);
            container.read(temporaryChatEnabledProvider.notifier).set(false);
          }
          container.read(pendingFolderIdProvider.notifier).set('shore');
          void goAway() {
            leave(container);
            container.read(pendingFolderIdProvider.notifier).set('marsh');
          }

          final send = durableSend(
            container,
            'Any egrets?',
            null,
            onAssistantPlaceholderCreated: (_) {
              if (!waits) scheduleMicrotask(goAway);
            },
          );
          if (waits) {
            await pumpEventQueue();
            goAway();
            permissions.complete(rights(enforced: enforced));
          }
          await Future.any<void>([send, adapter.asked.future]);

          check(adapter.runs).equals(0);
          await send;
          check(container.read(activeConversationProvider)?.id).equals(open);
          check(container.read(pendingFolderIdProvider)).equals('marsh');
          check(
            container
                .read(chatMessagesProvider)
                .where((m) => m.content == 'Any egrets?'),
          ).isEmpty();
          final kept = await store.select(store.chats).get();
          final rows = await store.select(store.messages).get();
          if (enforced) {
            check(kept).isEmpty();
            return;
          }
          check(kept.map((chat) => chat.folderId)).deepEquals(['shore']);
          check(rows.map((row) => row.role))
              .unorderedEquals(['user', 'assistant']);
          final answer = rows.singleWhere((row) => row.role == 'assistant');
          check(jsonDecode(answer.payload) as Map<String, dynamic>)
              .has((it) => it['isStreaming'], 'isStreaming')
              .equals(false);
        });
      }
    }
  }

  test('a call\'s exchange with a Direct model is kept in its own chat when '
      'New Chat is pressed while the account is asked', () async {
    final adapter = _WaitingAdapter();
    final (:container, :store, :permissions) = inAccount(adapter);
    final send = durableSend(
      container,
      'Any egrets?',
      null,
      voice: const ChatSendVoiceContext.answered(
        userVoice: {},
        reply: ChatVoiceReply(text: 'Two.', model: 'voice', voice: {}),
      ),
    );
    await pumpEventQueue();
    check(
      container
          .read(chatMessagesProvider.notifier)
          .wasAskedHere(container.read(chatMessagesProvider).last.id),
    ).isTrue();
    startNewChat(container);
    container.read(pendingFolderIdProvider.notifier).set('marsh');
    permissions.complete(rights(enforced: false));
    await send;
    check(container.read(activeConversationProvider)).isNull();
    check(container.read(pendingFolderIdProvider)).equals('marsh');
    check(await store.select(store.chats).get()).length.equals(1);
  });

  group('an MCP approval a Direct reply waits on', () {
    const approval = DirectToolApprovalRequest(
      id: 'mcp-approval-synthetic-1',
      serverName: 'Garden tools',
      toolName: 'water_beds',
      callId: 'call-1',
      argumentsJson: '{}',
    );

    test('opens a waiting prompt in its on-device chat, and its answer '
        'settles it', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final changes = <WaitingPromptChange>[];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      final send = durableSend(container, 'Water the beds', null);
      await adapter.asked.future;
      final chat = container.read(activeConversationProvider)!;

      adapter.events.add(const DirectMcpApprovalRequested(approval));
      await pumpEventQueue();
      final opened = changes.single as WaitingPromptOpened;
      check(opened.key).equals(approval.id);
      check(opened.scope).equals(const NotificationScope.direct());
      check(opened.chatId).equals(chat.id);
      check(opened.group).equals('chat:${chat.id}');
      check(container.read(localChatGenerationsWaitingProvider)).equals(1);

      adapter.events.add(
        const DirectMcpApprovalResolved(
          request: approval,
          decision: DirectToolApprovalDecision.allowOnce,
        ),
      );
      await pumpEventQueue();
      check(changes.last)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(approval.id);
      check(container.read(localChatGenerationsWaitingProvider)).equals(0);

      adapter.events
        ..add(const DirectContentDelta('Watered.'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await send;
      check(changes).length.equals(2);
    });

    for (final end in ['ends', 'is stopped']) {
      test('one still open when the reply $end is settled', () async {
        final adapter = _WaitingAdapter();
        final container = _directContainer(adapter);
        final changes = <WaitingPromptChange>[];
        container.read(waitingPromptChangesProvider).stream.listen(changes.add);
        final send = durableSend(container, 'Water the beds', null);
        await adapter.asked.future;
        adapter.events.add(const DirectMcpApprovalRequested(approval));
        await pumpEventQueue();

        if (end != 'ends') container.read(stopGenerationProvider)();
        adapter.events.add(const DirectStreamDone());
        await adapter.finish();
        await send;
        check(changes.last)
            .isA<WaitingPromptSettled>()
            .has((it) => it.key, 'key')
            .equals(approval.id);
        final card = container.read(chatMessagesProvider).last.metadata;
        check((card!['directMcpApproval'] as Map)['state']).equals('denied');
      });
    }
  });

  // Sign-out and an app data clear cancel every run this way.
  test('a Direct reply cancelled from outside its chat stops showing as '
      'answering', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);
    final send = durableSend(container, 'Draft a synthetic poem', null);
    await adapter.asked.future;
    final chat = container.read(activeConversationProvider)!;
    check(_answering(container, chat)).isTrue();

    final cancelled = container.read(directRunRegistryProvider).cancelAll();
    await send;
    await adapter.finish();
    await Future.wait(cancelled);
    check(_answering(container, chat)).isFalse();
    check(container.read(localChatGenerationActiveProvider)).isFalse();
  });

  // A queued batch carries the context it was queued with; the composer's
  // own context is someone else's.
  group('context given to the send', () {
    const note = ChatContextAttachment(
      id: 'note-1',
      type: ChatContextAttachmentType.note,
      displayName: 'Glaze notes',
    );

    test('is the context the send judges, not the composer\'s', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);

      await check(
        durableSend(
          container,
          'And the glaze?',
          null,
          contextAttachments: [note],
        ),
      ).throws<ChatContextNotTakenException>();
      check(adapter.runs).equals(0);
    });

    test('leaves the composer\'s own context out, and in place', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      container
          .read(contextAttachmentsProvider.notifier)
          .addWeb(
            url: 'https://example.test/kilns',
            displayName: 'Kilns',
            content: 'Kilns fire to cone six.',
          );

      final send = durableSend(
        container,
        'And the glaze?',
        null,
        contextAttachments: const [],
      );
      await adapter.asked.future;
      adapter.events.add(const DirectStreamDone());
      await adapter.finish();
      await send;
      check(adapter.runs).equals(1);
      check(container.read(contextAttachmentsProvider)).length.equals(1);
    });
  });

  // A chat begun with only a picture is named for it, not "New Chat".
  test('a Direct send without words is titled by its files', () async {
    final image = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
    final adapter = _WaitingAdapter();
    final container = _directContainer(
      adapter,
      tray: [
        FileUploadState(
          file: File('/synthetic/tray/chart.png'),
          fileName: 'chart.png',
          fileSize: 3,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: image,
          isImage: true,
          base64DataUrl: image,
        ),
      ],
    );

    final send = durableSend(container, '', [image]);
    await adapter.asked.future;

    check(adapter.runs).equals(1);
    final asked = adapter.requests.single.messages.last;
    check(asked.parts.single).isA<DirectImagePart>();
    check(container.read(chatMessagesProvider).first.content).equals('');
    check(container.read(activeConversationProvider)?.title)
        .equals('chart.png');

    adapter.events
      ..add(const DirectContentDelta('A bar chart.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await send;

    // The image the message is saved with keeps its name after the send.
    final userMessage = container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.role == 'user');
    check(userMessage.files).isNotNull().deepEquals([
      {'type': 'image', 'url': image, 'name': 'chart.png'},
    ]);
  });

  // An image kept on the server is fetched only after the turn is saved,
  // and the chat is named as it is saved, from the name the tray shows.
  test('a Direct send of a server image alone is titled by it', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(
      adapter,
      tray: [
        FileUploadState(
          file: File('/synthetic/tray/scan.png'),
          fileName: 'scan.png',
          fileSize: 3,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: 'file-scan',
          isImage: true,
        ),
      ],
    );

    // No server here to fetch it from: the send stops once the turn is
    // saved.
    await check(durableSend(container, '', ['file-scan']))
        .throws<DirectChatInputException>();

    check(container.read(activeConversationProvider)?.title).equals('scan.png');
  });

  group('New Chat while a Direct reply runs', () {
    test('leaves the reply running in its own chat, which stores it', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final send = durableSend(container, 'Describe the invented reef', null);
      await adapter.asked.future;
      adapter.events.add(const DirectContentDelta('Coral'));
      await pumpEventQueue();
      final chat = container.read(activeConversationProvider)!;

      startNewChat(
        container,
        modelForNewConversation: container.read(selectedModelProvider),
      );

      adapter.events
        ..add(const DirectContentDelta(' and kelp'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await send;

      check(container.read(activeConversationProvider)).isNull();
      check(container.read(chatMessagesProvider)).isEmpty();
      final rows = await container
          .read(directLocalDatabaseProvider)
          .messagesDao
          .getForChat(chat.id);
      check(rows.singleWhere((row) => row.role == 'assistant').content)
          .equals('Coral and kelp');
    });

    // Until its chat is stored, the run takes "no chat open" for its own
    // chat, so left running it would answer into the new one.
    test('stops a reply whose chat is not stored yet', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final model = container.read(selectedModelProvider);
      final send = durableSend(
        container,
        'Describe the invented lagoon',
        null,
        onAssistantPlaceholderCreated: (_) => scheduleMicrotask(
          () => startNewChat(container, modelForNewConversation: model),
        ),
      );
      // The send ending, or the adapter being asked: whichever comes first.
      await Future.any<void>([send, adapter.asked.future]);

      check(adapter.runs).equals(0);
      await send;
      check(container.read(chatMessagesProvider).where((m) => m.isStreaming))
          .isEmpty();
    });
  });

  // The phone keeps a chat no account owns open across an Open WebUI
  // account change (the shared reset), its reply with it.
  group('a Direct reply in a chat kept on this device, across an Open WebUI '
      'account change', () {
    test('runs to the end and is stored when the change asks '
        'nothing', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final send = durableSend(container, 'Tell me about currents', null);
      await adapter.asked.future;
      adapter.events.add(const DirectContentDelta('First half'));
      await pumpEventQueue();
      final chat = container.read(activeConversationProvider)!;

      resetOpenWebUiAccountState(container);
      check(container.read(activeConversationProvider)?.id).equals(chat.id);

      adapter.events
        ..add(const DirectContentDelta(' and the rest'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await send;
      final shown = container.read(chatMessagesProvider).last;
      check(shown.content).equals('First half and the rest');
      check(shown.isStreaming).isFalse();
    });

    test('Switch Anyway leaves it running, in the chat that stays open', () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final send = durableSend(container, 'Tell me about tides', null);
      await adapter.asked.future;
      adapter.events.add(const DirectContentDelta('Words that came'));
      await pumpEventQueue();
      final chat = container.read(activeConversationProvider)!;

      // What the phone does once the user agrees to switch.
      container.read(accountChangeStopRepliesProvider)();
      await pumpEventQueue();
      check(_answering(container, chat)).isTrue();
      resetOpenWebUiAccountState(container);

      check(container.read(activeConversationProvider)?.id).equals(chat.id);
      adapter.events
        ..add(const DirectContentDelta(', and more'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await send;
      final shown = container.read(chatMessagesProvider).last;
      check(shown.content).equals('Words that came, and more');
      check(shown.isStreaming).isFalse();
    });
  });
  test(
    'a Direct send rejected for an unsupported image never fires onTurnStarted',
    () async {
      final image = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
      final adapter = _WaitingAdapter();
      final profile = DirectConnectionProfile(
        id: 'profile-text-only',
        name: 'Text-only provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      );
      final models = DirectModelRegistry();
      final textOnlyModel = models.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'text-only', isMultimodal: false),
      ]).single;
      final container = ProviderContainer(
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          directLocalDatabaseProvider.overrideWith((ref) {
            final database = AppDatabase(NativeDatabase.memory());
            ref.onDispose(() => unawaited(database.close()));
            return database;
          }),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWithValue(textOnlyModel),
          reviewerModeProvider.overrideWithValue(false),
          directConnectionProfilesProvider.overrideWith(
            () => _FixedProfiles(profile),
          ),
          directModelRegistryProvider.overrideWithValue(models),
          directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
          attachedFilesProvider.overrideWith(
            () => _Tray([
              FileUploadState(
                file: File('/synthetic/tray/photo.png'),
                fileName: 'photo.png',
                fileSize: 3,
                progress: 1,
                status: FileUploadStatus.completed,
                fileId: image,
                isImage: true,
                base64DataUrl: image,
              ),
            ]),
          ),
          webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
          codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
        ],
      );
      addTearDown(container.dispose);

      var turnStarted = false;
      await check(
        durableSend(container, 'Describe this photo', [
          image,
        ], onTurnStarted: () => turnStarted = true),
      ).throws<DirectChatInputException>();

      check(turnStarted).isFalse();
      check(adapter.runs).equals(0);
    },
  );

  test(
    'stored Direct sends keep placeholder ownership across turns and recovery',
    () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);

      ChatSendPlaceholderHandle? turn1Handle;
      var turn1OwnedAtStart = false;
      final turn1 = durableSend(
        container,
        'First stored Direct prompt',
        null,
        onAssistantPlaceholderCreated: (handle) => turn1Handle = handle,
        onTurnStarted: () {
          turn1OwnedAtStart = turn1Handle?.ownsActiveChat(container) ?? false;
        },
      );
      await adapter.asked.future;

      final activeAfterTurn1 = container.read(activeConversationProvider);
      check(activeAfterTurn1).isNotNull();
      check(turn1OwnedAtStart).isTrue();
      check(turn1Handle!.ownsActiveChat(container)).isTrue();
      check(
        container.read(directRunRegistryProvider).hasLiveIntent((
          ownerConversationId: directRunOwnerScopeForTest(
            container,
            activeAfterTurn1!,
          ),
          assistantMessageId: turn1Handle!.assistantMessageId,
        )),
      ).isTrue();

      adapter.events
        ..add(const DirectContentDelta('First reply.'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await turn1;

      adapter.prepareNextRun();
      ChatSendPlaceholderHandle? turn2Handle;
      var turn2OwnedAtStart = false;
      final turn2 = durableSend(
        container,
        'Second stored Direct prompt',
        null,
        onAssistantPlaceholderCreated: (handle) => turn2Handle = handle,
        onTurnStarted: () {
          turn2OwnedAtStart = turn2Handle?.ownsActiveChat(container) ?? false;
        },
      );
      await adapter.asked.future;

      check(turn2OwnedAtStart).isTrue();
      check(turn2Handle!.ownsActiveChat(container)).isTrue();

      // Recovery on a stored Direct chat relies on ownsActiveChat(ref).
      recoverFailedChatSend(container, StateError('dropped'), turn2Handle);
      final assistant = container
          .read(chatMessagesProvider)
          .firstWhere((m) => m.id == turn2Handle!.assistantMessageId);
      check(assistant.isStreaming).isFalse();
      check(assistant.error).isNotNull();

      adapter.events.add(const DirectStreamDone());
      await adapter.finish();
      await turn2;
    },
  );

  const image = 'data:image/png;base64,AAAA';
  final photo = FileUploadState(
    file: File('/synthetic/tray/photo.png'),
    fileName: 'photo.png',
    fileSize: 3,
    progress: 1,
    status: FileUploadStatus.completed,
    fileId: image,
    isImage: true,
    base64DataUrl: image,
  );
  Condition<DirectFileRefusedException> isRefusedFor(
    FileRefusalReason reason,
  ) =>
      (it) => it.has((e) => e.refusal.reason, 'reason').equals(reason);

  /// The composer is open, with Image Generation on.
  Future<void> composing(ProviderContainer container) async {
    final open = container.listen(openRouterImageListNeededProvider, (_, _) {});
    addTearDown(open.close);
    await container.read(directConnectionProfilesProvider.future);
    await pumpEventQueue();
  }

  test('a picture the image model cannot take is refused before the message '
      'shows', () async {
    for (final (takes, words, reason) in [
      (0, 'Make it snow', FileRefusalReason.imageModelTakesNoImages),
      (1, '', FileRefusalReason.pictureNeedsWords),
    ]) {
      final adapter = _ImageModelAdapter(takes);
      final container = _directContainer(
        adapter,
        drawsOnOpenRouter: true,
        tray: [photo],
      );
      await composing(container);
      final steps = <String>[];
      await check(
        durableSend(
          container,
          words,
          [image],
          onAssistantPlaceholderCreated: (_) => steps.add('placeholder'),
          // A queue lets go of its messages with this.
          onCommitted: () => steps.add('committed'),
          onTurnStarted: () => steps.add('started'),
        ),
      ).throws<DirectFileRefusedException>(isRefusedFor(reason));
      check(steps).isEmpty();
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(activeConversationProvider)).isNull();
      check((adapter.runs, adapter.listed)).equals((0, 1));
    }
  });

  for (final (length, fits) in [(32000, true), (32700, false)]) {
    test('a document of $length characters ${fits ? 'goes' : 'does not go'} '
        'with a question for a picture', () async {
      final directory = Directory.systemTemp.createTempSync('direct-plan-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/plan.txt')
        ..writeAsStringSync('x' * length);
      const fileId = '${kDirectLocalDocumentAttachmentPrefix}plan';
      final adapter = _ImageModelAdapter(0);
      final container = _directContainer(
        adapter,
        drawsOnOpenRouter: true,
        tray: [
          FileUploadState(
            file: file,
            fileName: 'plan.txt',
            fileSize: length,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: fileId,
          ),
        ],
        trustKey: () async => List<int>.filled(32, 7),
      );
      final send = durableSend(container, 'Make it snow', [fileId]);
      if (!fits) {
        await check(send).throws<DirectFileRefusedException>(
          isRefusedFor(FileRefusalReason.tooMuchText),
        );
        check(adapter.runs).equals(0);
        return;
      }
      await adapter.asked.future;
      final sent = openRouterLatestWords(adapter.requests.single.messages)!;
      check(sent.length).isLessOrEqual(kMaxOpenRouterImagePromptCharacters);
      check(sent).endsWith('>>>');
      adapter.events.add(const DirectStreamDone());
      await adapter.finish();
      await send;
    });
  }

  test('a picture goes while it is not known what the image model '
      'takes', () async {
    final adapter = _ImageModelAdapter(0);
    final container = _directContainer(
      adapter,
      drawsOnOpenRouter: true,
      tray: [photo],
    );
    final send = durableSend(container, 'Make it snow', [image]);
    await adapter.asked.future;
    check(adapter.requests.single.imageGenerationModel)
        .equals(openRouterImageModel(null));
    // Known the next time.
    check(adapter.listed).equals(1);
    adapter.events.add(const DirectStreamDone());
    await adapter.finish();
    await send;
  });

  test('the list of image models is asked for only with Image Generation '
      'on', () async {
    final adapter = _ImageModelAdapter(1);
    final container = _directContainer(adapter, drawsOnOpenRouter: true);
    container.read(imageGenerationEnabledProvider.notifier).set(false);
    await composing(container);
    check(adapter.listed).equals(0);
    container.read(imageGenerationEnabledProvider.notifier).set(true);
    await pumpEventQueue();
    check(adapter.listed).equals(1);
  });

  test('a refused Regenerate leaves the answer', () async {
    final adapter = _ImageModelAdapter(0);
    final container = _directContainer(adapter, drawsOnOpenRouter: true);
    await composing(container);
    final messages = [
      ChatMessage(
        id: 'question',
        role: 'user',
        content: 'Make it snow',
        timestamp: DateTime.utc(2026),
        attachmentIds: const [image],
      ),
      ChatMessage(
        id: 'answer',
        role: 'assistant',
        content: 'Snow, as asked.',
        timestamp: DateTime.utc(2026),
        model: container.read(selectedModelProvider)!.id,
      ),
    ];
    container
        .read(activeConversationProvider.notifier)
        .set(
          asToldTo(
            Conversation(
              id: 'local:snow',
              title: 'Snow',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: messages,
            ),
            container
                .read(effectiveDirectConnectionProfilesProvider)
                .requireValue
                .single,
          ),
        );
    container.read(chatMessagesProvider.notifier).setMessages(messages);

    await check(regenerateHistoricalMessageById(container, 'answer'))
        .throws<DirectFileRefusedException>(
          isRefusedFor(FileRefusalReason.imageModelTakesNoImages),
        );
    final shown = container.read(chatMessagesProvider);
    check(shown.map((m) => m.id)).deepEquals(['question', 'answer']);
    check(shown.last)
      ..has((m) => m.content, 'content').equals('Snow, as asked.')
      ..has((m) => m.error, 'error').isNull()
      ..has((m) => m.versions, 'versions').isEmpty()
      ..has((m) => m.metadata?['archivedVariant'], 'archived').isNull();
    check(adapter.runs).equals(0);
  });

  test('a picture asked for on OpenRouter names the earlier one that its '
      'request, words alone, does not carry', () async {
    final adapter = _WaitingAdapter(key: kOpenAiCompatibleAdapterKey);
    final container = _directContainer(adapter, drawsOnOpenRouter: true);
    container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'shown',
        role: 'user',
        content: 'Which bird?',
        timestamp: DateTime.utc(2026),
        files: const [
          {
            'type': 'image',
            'url': 'data:image/png;base64,AAAA',
            'name': 'heron.png',
          },
        ],
      ),
      ChatMessage(
        id: 'seen',
        role: 'assistant',
        content: 'A heron.',
        timestamp: DateTime.utc(2026),
      ),
    ]);
    final send = durableSend(container, 'Draw it in snow', null);
    await adapter.asked.future;
    check(adapter.requests.single.enableImageGeneration).isTrue();
    adapter.events
      ..add(const DirectContentDelta('Here it is.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await send;
    check(
      container
          .read(chatMessagesProvider)
          .last
          .statusHistory
          .map((status) => status.description),
    ).deepEquals([CoreStrings.of('en').attachmentLeftOut('heron.png')]);
  });

  test(
    'temporary Direct sends keep placeholder ownership across turns',
    () async {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      container.read(temporaryChatEnabledProvider.notifier).set(true);

      ChatSendPlaceholderHandle? turn1Handle;
      var turn1OwnedAtStart = false;
      final turn1 = durableSend(
        container,
        'First temporary Direct prompt',
        null,
        onAssistantPlaceholderCreated: (handle) => turn1Handle = handle,
        onTurnStarted: () {
          turn1OwnedAtStart = turn1Handle?.ownsActiveChat(container) ?? false;
        },
      );
      await adapter.asked.future;
      check(turn1OwnedAtStart).isTrue();
      check(turn1Handle!.ownsActiveChat(container)).isTrue();

      adapter.events
        ..add(const DirectContentDelta('Temporary reply.'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await turn1;

      adapter.prepareNextRun();
      ChatSendPlaceholderHandle? turn2Handle;
      var turn2OwnedAtStart = false;
      final turn2 = durableSend(
        container,
        'Second temporary Direct prompt',
        null,
        onAssistantPlaceholderCreated: (handle) => turn2Handle = handle,
        onTurnStarted: () {
          turn2OwnedAtStart = turn2Handle?.ownsActiveChat(container) ?? false;
        },
      );
      await adapter.asked.future;
      check(turn2OwnedAtStart).isTrue();
      check(turn2Handle!.ownsActiveChat(container)).isTrue();

      adapter.events
        ..add(const DirectContentDelta('Second temporary reply.'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await turn2;
    },
  );

  for (final temporary in [true, false]) {
    test(
      'what changes in a ${temporary ? 'temporary' : 'stored'} chat while a '
      'Direct message\'s document is prepared stays as it is by then',
      () async {
        final directory = Directory.systemTemp.createTempSync(
          'direct-document-',
        );
        addTearDown(() => directory.deleteSync(recursive: true));
        final file = File('${directory.path}/tides.txt')
          ..writeAsStringSync('High water at noon.');
        const fileId = '${kDirectLocalDocumentAttachmentPrefix}tides';
        final preparing = Completer<void>();
        final key = Completer<List<int>>();
        final adapter = _WaitingAdapter();
        final container = _directContainer(
          adapter,
          tray: [
            FileUploadState(
              file: file,
              fileName: 'tides.txt',
              fileSize: file.lengthSync(),
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: fileId,
            ),
          ],
          trustKey: () {
            preparing.complete();
            return key.future;
          },
        );
        container.read(temporaryChatEnabledProvider.notifier).set(temporary);
        final first = durableSend(container, 'When is high water?', null);
        await adapter.asked.future;
        adapter.events.add(const DirectStreamDone());
        await adapter.finish();
        await first;

        adapter.prepareNextRun();
        final second = durableSend(container, 'And in this table?', [fileId]);
        await preparing.future;
        final open = container.read(activeConversationProvider)!;
        container
            .read(activeConversationProvider.notifier)
            .set(
              open.copyWith(title: 'Tides', chatParams: {'temperature': 0.2}),
            );
        key.complete(List<int>.filled(32, 7));
        await adapter.asked.future;

        final after = container.read(activeConversationProvider)!;
        check(after.chatParams).deepEquals({'temperature': 0.2});
        check(after.title).equals('Tides');
        check(after.id).equals(open.id);
        check(after.messages.map((message) => message.content))
            .contains('And in this table?');

        adapter.events.add(const DirectStreamDone());
        await adapter.finish();
        await second;
      },
    );
  }

  test('Open WebUI-stored Direct chat remap keeps placeholder ownership and '
      'supports discard', () async {
    final adapter = _WaitingAdapter();
    final profile = DirectConnectionProfile(
      id: 'profile-owui',
      name: 'Local provider',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'http://localhost:11434',
    );
    final models = DirectModelRegistry();
    final model = models.replaceProfileModels(profile, [
      DirectRemoteModel(id: 'model-owui', isMultimodal: true),
    ]).single;
    final openWebUiDb = AppDatabase(NativeDatabase.memory());
    addTearDown(openWebUiDb.close);
    final remapper = IdRemapper(openWebUiDb);
    addTearDown(remapper.dispose);
    final remapEngine = _RemapSyncEngine(remapper);

    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWithValue(openWebUiDb),
        directLocalDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        syncEngineProvider.overrideWith(() => remapEngine),
        isAuthenticatedProvider2.overrideWithValue(true),
        directHistoryPolicyProvider.overrideWith(_SyncWithOpenWebUiPolicy.new),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(model),
        reviewerModeProvider.overrideWithValue(false),
        directConnectionProfilesProvider.overrideWith(
          () => _FixedProfiles(profile),
        ),
        directModelRegistryProvider.overrideWithValue(models),
        directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([adapter]),
        ),
        attachedFilesProvider.overrideWith(() => _Tray(const [])),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);

    ChatSendPlaceholderHandle? handle;
    final send = durableSend(
      container,
      'Synced Direct prompt',
      null,
      onAssistantPlaceholderCreated: (created) => handle = created,
    );
    await adapter.asked.future;

    final localActive = container.read(activeConversationProvider)!;
    check(chatStorageKindOf(localActive)).equals(ChatStorageKind.openWebUi);
    check(handle!.ownsActiveChat(container)).isTrue();

    // Remap the Open WebUI chat id in place while the Direct run is live.
    // Awaiting the remap event is the milestone: the run's own listener rebinds
    // registry and owner synchronously as it is delivered.
    const serverId = 'server-direct-42';
    final remapDelivered = remapper.remapEvents.first;
    await remapper.remapChat(
      localId: localActive.id,
      serverId: serverId,
      serverCreatedAt: 1,
      serverUpdatedAt: 2,
    );
    await remapDelivered;
    final remappedActive = withChatStorageProvenance(
      localActive.copyWith(id: serverId),
      ChatStorageKind.openWebUi,
    );
    container.read(activeConversationProvider.notifier).set(remappedActive);
    // The row that spins follows the chat to the server's id.
    check(_answering(container, remappedActive)).isTrue();
    check(_answering(container, localActive)).isFalse();

    check(handle!.ownsActiveChat(container)).isTrue();
    check(
      container.read(directRunRegistryProvider).hasLiveIntent((
        ownerConversationId: directRunOwnerScopeForTest(
          container,
          remappedActive,
        ),
        assistantMessageId: handle!.assistantMessageId,
      )),
    ).isTrue();

    // discardUncommittedChatSend also relies on handle._owns(ref, active).
    discardUncommittedChatSend(container, handle);
    check(
      container
          .read(chatMessagesProvider)
          .where((m) => m.id == handle!.assistantMessageId),
    ).isEmpty();

    adapter.events.add(const DirectStreamDone());
    await adapter.finish();
    await send;
    check(_answering(container, remappedActive)).isFalse();
  });
}
