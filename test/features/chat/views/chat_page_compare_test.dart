import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/chat/widgets/openwebui_task_list.dart';
import 'package:conduit/features/chat/widgets/chat_send_flight.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/visualization_tool_call.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

part 'chat_page_compare_context.dart';
part 'chat_page_compare_fakes.dart';

/// "Compare models" through the page that really admits the turn: a refusal
/// is explained and the composer keeps what the user wrote.
void main() {
  final l10n = AppLocalizationsEn();

  setUpAll(useTemporaryFolder);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  /// Frames for a change made to the page's own state, which waits on
  /// nothing outside the test's clock.
  Future<void> layOut(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  /// Closes the page [compareOnPage] opened; a second call does nothing.
  Future<void> Function() closePage = () async {};

  /// A test of the page from [compareOnPage], which it closes before
  /// returning. A tear-down would be too late: flutter_test checks for pending
  /// timers as soon as a test returns, and a send can leave the page's
  /// Markdown service starting a worker isolate, whose timers end only when
  /// the container disposes the service.
  void testPage(String description, WidgetTesterCallback body) {
    testWidgets(description, (tester) async {
      await body(tester);
      await closePage();
    });
  }

  /// Opens the page on a stored chat and runs the real command to its start
  /// button: overflow menu, "Compare models", a second slot, Compare. [db] is
  /// the database a turn is admitted into; without one admission is refused.
  Future<ProviderContainer> compareOnPage(
    WidgetTester tester, {
    AppDatabase? db,
    bool ordinarySend = false,
    bool online = true,
    bool modelPicked = true,
    Future<List<Model>>? modelList,
    bool holdDrain = false,
    bool newChat = false,
    Conversation? conversation,
    bool reviewer = false,
    Model? model,
    DirectConnectionProfile? directProfile,
    List<ChatMessage> transcript = const <ChatMessage>[],
    String? followUp,
    String? visualizationMessage,
    List<Override> overrides = const <Override>[],
    void Function(ProviderContainer container)? whileSending,
  }) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    late final ProviderContainer container;
    var closed = false;
    closePage = () async {
      if (closed) return;
      closed = true;
      // Dropping the streaming placeholders ends the task poll they started.
      container.read(chatMessagesProvider.notifier)
        ..clearMessages()
        ..finishStreaming();
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await settle(tester);
      if (db != null) await pumpDatabaseOperation(tester, db.close);
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    };
    // A test that fails before the end still closes the page.
    addTearDown(closePage);
    final chat = withChatStorageProvenance(
      Conversation(
        id: 'stored-chat',
        title: 'A chat',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
      ),
      ChatStorageKind.openWebUi,
    );
    container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWith(_Advanced.new),
        apiServiceProvider.overrideWithValue(
          _QuietApi(
            serverConfig: const ServerConfig(
              id: 'page',
              name: 'page',
              url: 'https://page.example.test',
            ),
            workerManager: WorkerManager(),
          ),
        ),
        // Without a database a durable comparison cannot be admitted, so the
        // real admission refuses it before anything is written.
        appDatabaseProvider.overrideWith((ref) => db),
        syncEngineProvider.overrideWith(() => _NoDrainEngine(hold: holdDrain)),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(reviewer),
        selectedModelProvider.overrideWith(
          () => _Selected(modelPicked ? model : null, picked: modelPicked),
        ),
        activeConversationProvider.overrideWith(
          () => _Active(newChat ? null : (conversation ?? chat)),
        ),
        chatMessagesProvider.overrideWith(() => _Messages(transcript)),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        isChatStreamingProvider.overrideWith((ref) => false),
        isOnlineProvider.overrideWithValue(online),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(() => _Models(modelList)),
        foldersProvider.overrideWith(_Folders.new),
        toolsListProvider.overrideWith(_Tools.new),
        comparisonCommandAvailableProvider.overrideWithValue(true),
        personalizationSettingsProvider.overrideWith(_Personalization.new),
        directConnectionProfilesProvider.overrideWith(
          directProfile == null
              ? _NoProfiles.new
              : () => _FixedDirectProfiles(directProfile),
        ),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        ...overrides,
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await settle(tester);

    if (followUp != null) {
      await tester.tap(find.text(followUp));
      await settle(tester);
      return container;
    }
    if (visualizationMessage != null) {
      // As a chart's `sendMessage` does once the user agrees.
      final scope = tester.widget<VisualizationMessageScope>(
        find.byType(VisualizationMessageScope),
      );
      unawaited(scope.send!(visualizationMessage));
      await settle(tester);
      return container;
    }
    await tester.enterText(find.byType(TextField), 'compare this');
    if (ordinarySend) {
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      whileSending?.call(container);
      await settle(tester);
      return container;
    }
    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    await tester.tap(find.text(l10n.chatCompareModelsAction));
    await settle(tester);
    // The chat's own model fills the first slot; the same model twice is a
    // valid pair.
    await tester.tap(find.byKey(const ValueKey<String>('comparison-slot-1')));
    await settle(tester);
    await tester.tap(find.text('Alpha').last);
    await settle(tester);
    await tester.tap(
      find.widgetWithText(ElevatedButton, l10n.chatCompareStart),
    );
    await settle(tester);
    return container;
  }

  String composerText(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  testPage('a refused comparison explains itself and keeps the draft', (
    tester,
  ) async {
    final container = await compareOnPage(tester);

    expect(find.text(l10n.chatCompareErrorUnavailable), findsOneWidget);
    expect(composerText(tester), 'compare this');
    // Nothing was admitted: the transcript is as it was.
    expect(container.read(chatMessagesProvider), isEmpty);
  });

  testPage('an admitted comparison puts both answers in the chat and '
      'clears the draft', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.runAsync(
      () => db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          ),
    );
    final container = await compareOnPage(tester, db: db);

    expect(composerText(tester), isEmpty);
    final turn = container.read(chatMessagesProvider);
    expect(
      [for (final message in turn) message.role],
      ['user', 'assistant', 'assistant'],
    );
  });

  for (final newChat in [true, false]) {
    testPage('a comparison that can\'t be stored in ${newChat ? 'a new' : 'its'} '
        'chat is out of it, its words back in the box', (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      await tester.runAsync(() async {
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'stored-chat',
                title: 'A chat',
                createdAt: 1,
                updatedAt: 1,
                bodySynced: const Value(true),
              ),
            );
        await db.customStatement(
          'CREATE TRIGGER full BEFORE INSERT ON outbox_ops '
          "BEGIN SELECT RAISE(ABORT, 'full'); END",
        );
      });
      final container = await compareOnPage(tester, db: db, newChat: newChat);
      expect(container.read(chatMessagesProvider), isEmpty);
      expect(
        container.read(activeConversationProvider)?.id,
        newChat ? isNull : 'stored-chat',
      );
      expect(composerText(tester), 'compare this');
    });
  }

  // The second is stored here, and not made by its server yet. The last is a
  // comparison in a new chat.
  for (final chatId in ['stored-chat', 'local:stored-chat', null]) {
    testPage(
      '${chatId == null ? 'a comparison in a new chat' : 'ordinary admission'} '
      'clears its draft before the network drain completes, in chat $chatId',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        if (chatId != null) await tester.runAsync(
          () => db
              .into(db.chats)
              .insert(
                ChatsCompanion.insert(
                  id: chatId,
                  title: 'A chat',
                  createdAt: 1,
                  updatedAt: 1,
                  bodySynced: const Value(true),
                ),
              ),
        );
        final container = await compareOnPage(
          tester,
          db: db,
          ordinarySend: chatId != null,
          newChat: chatId == null,
          holdDrain: true,
          conversation: withChatStorageProvenance(
            Conversation(
              id: chatId ?? '',
              title: 'A chat',
              createdAt: DateTime.utc(2026, 7, 13),
              updatedAt: DateTime.utc(2026, 7, 13),
            ),
            ChatStorageKind.openWebUi,
          ),
        );
        final engine =
            container.read(syncEngineProvider.notifier) as _NoDrainEngine;
        try {
          // The drain is asked for once the message is admitted, and is held.
          await pumpDatabaseOperation(tester, () => engine.asked.future);
          await tester.pump();
          expect(composerText(tester), isEmpty);
          expect(engine.gate.isCompleted, isFalse);
          expect(
            container.read(chatMessagesProvider).map((message) => message.role),
            ['user', 'assistant', if (chatId == null) 'assistant'],
          );
        } finally {
          engine.gate.complete();
          await settle(tester);
        }
      },
    );
  }

  // Send waits until every file in the tray is uploaded. A file attached
  // after that, while the send reads the draft's recordings, is not one it
  // checked: the message goes without it, and it stays for the next one.
  testPage('a file attached while a send is admitted stays in the tray', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.runAsync(
      () => db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          ),
    );
    final checked = _upload(
      'checked.txt',
      status: FileUploadStatus.completed,
      fileId: 'file-checked',
    );
    final later = _upload('later.txt', status: FileUploadStatus.uploading);
    final container = await compareOnPage(
      tester,
      db: db,
      ordinarySend: true,
      online: false,
      overrides: [
        attachedFilesProvider.overrideWith(() => _Tray([checked])),
      ],
      whileSending: (container) =>
          (container.read(attachedFilesProvider.notifier) as _Tray).put(later),
    );

    final sent = container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.role == 'user');
    expect(sent.attachmentIds, ['file-checked']);
    expect(container.read(attachedFilesProvider), [same(later)]);
    expect(find.text(l10n.chatQueuedSnackBar), findsOneWidget);
  });

  // With no model picked, the send waits for the model list. What it was asked
  // for is then gone, and nothing takes its place.
  for (final MapEntry(key: what, value: change)
      in _changesWhileASendWaits.entries) {
    testPage('a send waiting for a model sends nothing once $what', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      final listed = Completer<List<Model>>();
      final checked = _upload(
        'checked.txt',
        status: FileUploadStatus.completed,
        fileId: 'file-checked',
      );
      final container = await compareOnPage(
        tester,
        db: db,
        newChat: true,
        ordinarySend: true,
        modelPicked: false,
        modelList: listed.future,
        overrides: [
          attachedFilesProvider.overrideWith(() => _Tray([checked])),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_signIn),
          ),
        ],
      );

      bool stand() => tester
          .state<ChatSendFlightScopeState>(find.byType(ChatSendFlightScope))
          .showsCopy;
      await tester.pump();
      expect(stand(), isTrue);
      final top = _composerTop(tester);
      change(container);
      await tester.pump();
      await tester.pump();
      expect(stand(), what != 'another account signs in');
      // Its card went at the press, and the gap over the box with it.
      container.read(attachedFilesProvider.notifier).state = const [];
      await tester.pump();
      if (what != 'a page is attached') {
        expect(_composerTop(tester), top);
      }
      container.read(attachedFilesProvider.notifier).state = [checked];
      listed.complete(const [Model(id: 'alpha', name: 'Alpha')]);
      await settle(tester);

      expect(container.read(chatMessagesProvider), isEmpty);
      final queued = await tester.runAsync(() => db.select(db.outboxOps).get());
      expect(queued, isEmpty);
      expect(container.read(attachedFilesProvider), [same(checked)]);
      // Another account's box doesn't get the words of the first one.
      final another = what == 'another account signs in';
      expect(composerText(tester), another ? isEmpty : 'compare this');
    });
  }

  testPage('a tapped follow-up takes the chat\'s tools, not the context tray', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.runAsync(
      () => db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          ),
    );
    final listed = Completer<List<Model>>();
    final container = await compareOnPage(
      tester,
      db: db,
      followUp: 'Is the water hot yet?',
      modelPicked: false,
      modelList: listed.future,
      transcript: [
        ChatMessage(
          id: 'user-1',
          role: 'user',
          content: 'Is the kettle on?',
          timestamp: DateTime.utc(2026, 11, 3),
        ),
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: 'It is.',
          timestamp: DateTime.utc(2026, 11, 3),
          model: 'alpha',
          followUps: const ['Is the water hot yet?'],
        ),
      ],
      overrides: [
        selectedToolIdsProvider.overrideWith(
          () => _PickedTools(const ['kettle-tools']),
        ),
        contextAttachmentsProvider.overrideWith(_PondNote.new),
      ],
    );
    // It takes none, so one attached while it waits changes nothing.
    _attachPage(container);
    listed.complete(const [Model(id: 'alpha', name: 'Alpha')]);
    await settle(tester);

    final ops = await tester.runAsync(() => db.select(db.outboxOps).get());
    final completions = [
      for (final op in ops!)
        if (op.kind == 'requestCompletion')
          jsonDecode(op.payload) as Map<String, dynamic>,
    ];
    expect(completions, hasLength(1));
    expect(completions.single['toolIds'], ['kettle-tools']);
    final sent = container
        .read(chatMessagesProvider)
        .lastWhere((message) => message.role == 'user');
    expect(sent.files, isNull);
    expect(container.read(contextAttachmentsProvider), hasLength(2));
  });

  // The user agreed to the chart's words alone: what they attached is for
  // their own next message. While an answer runs they wait as typed ones do.
  for (final running in [false, true]) testPage(
      'a message a chart asks to send ${running ? 'waits in the queue while an '
          'answer runs, and ' : ''}leaves the context tray alone', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.runAsync(
      () => db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          ),
    );
    final container = await compareOnPage(
      tester,
      db: db,
      visualizationMessage: 'Show June',
      transcript: [
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: 'Rainfall by month.',
          timestamp: DateTime.utc(2026, 11, 3),
          model: 'alpha',
        ),
      ],
      overrides: [
        contextAttachmentsProvider.overrideWith(_PondNote.new),
        if (running) chatMainAnswerActiveProvider.overrideWithValue(true),
      ],
    );

    final ops = await tester.runAsync(() => db.select(db.outboxOps).get());
    if (running) {
      final waiting = container.read(activeChatDraftQueueProvider)!.drafts;
      expect(waiting.single.text, 'Show June');
      expect(waiting.single.contextAttachments, isEmpty);
      expect(ops, isEmpty);
      expect(container.read(chatMessagesProvider), hasLength(1));
      expect(container.read(contextAttachmentsProvider), hasLength(1));
      return;
    }
    expect([for (final op in ops!) op.kind], contains('requestCompletion'));
    final sent = container
        .read(chatMessagesProvider)
        .lastWhere((message) => message.role == 'user');
    expect(sent.content, 'Show June');
    expect(sent.files, isNull);
    expect(container.read(contextAttachmentsProvider), hasLength(1));
  });

  // A sent prompt is pinned to the top with room below it. When its turn
  // leaves the chat (an undo, a delete, a shorter branch), the turn before
  // it comes back into view rather than leaving that room on screen.
  testPage('removing the pinned turn shows the turn before it', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    await tester.runAsync(
      () => db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          ),
    );
    final firstTurn = [
      ChatMessage(
        id: 'user-1',
        role: 'user',
        content: 'Is the kettle on?',
        timestamp: DateTime.utc(2026, 11, 3),
      ),
      ChatMessage(
        id: 'assistant-1',
        role: 'assistant',
        content: 'It is.',
        timestamp: DateTime.utc(2026, 11, 3),
        model: 'alpha',
      ),
    ];
    final container = await compareOnPage(
      tester,
      db: db,
      ordinarySend: true,
      transcript: firstTurn,
    );
    final messages = container.read(chatMessagesProvider.notifier);
    expect(container.read(chatMessagesProvider), hasLength(4));
    messages.finishStreaming();
    await layOut(tester);
    final answer = find.text('It is.', findRichText: true);
    expect(tester.getRect(answer).bottom, lessThan(0));

    messages.setMessages(firstTurn);
    await layOut(tester);

    final transcript = tester.getRect(
      find.byKey(const ValueKey<String>('actual_messages')),
    );
    final composer = tester.getRect(find.byType(TextField));
    final shown = tester.getRect(answer);
    expect(shown.top, greaterThan(transcript.top + kToolbarHeight));
    expect(shown.bottom, lessThan(composer.top));
  });

  /// A Hermes chat with one turn, a second sent here and answered with
  /// [paragraphs] paragraphs, so its prompt is pinned at the top. Returns
  /// the page and the gateway it then reads the chat's transcript from.
  Future<(ProviderContainer, _ReloadingGateway, HermesDesktopApiService)>
  pinnedHermesTurn(WidgetTester tester, {required int paragraphs}) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    addTearDown(() {
      HermesLocalDocumentTrustStore.debugResetRuntimeState();
      PreferencesStore.debugReset();
    });
    final turn = _AnsweringDesktopHermesApi();
    final model = hermesSyntheticModel();
    final firstTurn = [
      ChatMessage(
        id: 'user-1',
        role: 'user',
        content: 'Is the kettle on?',
        timestamp: DateTime.utc(2026, 11, 3),
      ),
      ChatMessage(
        id: 'assistant-1',
        role: 'assistant',
        content: 'It is.',
        timestamp: DateTime.utc(2026, 11, 3),
        model: model.id,
      ),
    ];
    final chat = markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_desktop-session-1',
        title: 'Kettle',
        createdAt: DateTime.utc(2026, 11, 3),
        updatedAt: DateTime.utc(2026, 11, 3),
        messages: firstTurn,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'desktop-session-1',
        },
      ),
    );
    final container = await compareOnPage(
      tester,
      ordinarySend: true,
      conversation: chat,
      model: model,
      transcript: firstTurn,
      overrides: [
        hermesConfigProvider.overrideWith(_DesktopHermesConfig.new),
        _hermesService.overrideWith(() => _HermesService(turn)),
        hermesApiServiceProvider.overrideWith(
          (ref) => ref.watch(_hermesService),
        ),
      ],
    );
    final reply = List.filled(
      paragraphs,
      'Tea leaves steep for three minutes in water just off the boil.',
    ).join('\n\n');
    turn.events
      ..add(HermesTokenDelta(reply))
      ..add(const HermesRunDone());
    await tester.runAsync(turn.events.close);
    await layOut(tester);
    final gateway = _ReloadingGateway();
    var row = 40;
    gateway.rows = [
      for (final (role, text) in [
        ('user', 'Is the kettle on?'),
        ('assistant', 'It is.'),
        ('user', 'compare this'),
        ('assistant', reply),
      ])
        <String, dynamic>{'id': ++row, 'role': role, 'content': text},
    ];
    final service = gateway.service();
    container.read(_hermesService.notifier).use(service);
    await layOut(tester);
    return (container, gateway, service);
  }

  /// Asks the page to read the chat's transcript again, and waits for the
  /// read. Dio sends each request from `Future(...)`, a zero-delay timer
  /// that only a pump with a duration runs.
  Future<void> readAgain(
    WidgetTester tester,
    _ReloadingGateway gateway,
    HermesDesktopApiService hermes,
  ) async {
    hermes.refreshTranscript('desktop-session-1');
    await tester.pump(Duration.zero);
    await gateway.read.future;
  }

  Finder pinnedPrompt() => find.text('compare this', findRichText: true);
  Finder pinnedAnswer() =>
      find.textContaining('Tea leaves steep', findRichText: true).first;

  // Hermes's rows name each read's messages anew. Read again (the app
  // came back to the front, or the socket reconnected), the same turns
  // once took new ids: the pinned prompt read as gone, and the chat
  // jumped to its end.
  for (final paragraphs in [3, 30]) {
    testPage('a Hermes chat read again stays where it was '
        '($paragraphs paragraphs)', (tester) async {
      final (container, gateway, hermes) = await pinnedHermesTurn(
        tester,
        paragraphs: paragraphs,
      );
      final ids = container.read(chatMessagesProvider).map((m) => m.id);
      final prompt = tester.getRect(pinnedPrompt());
      final answer = tester.getRect(pinnedAnswer());
      final answerRow = tester.element(pinnedAnswer());

      await readAgain(tester, gateway, hermes);
      await layOut(tester);

      expect(tester.getRect(pinnedPrompt()), prompt);
      expect(tester.getRect(pinnedAnswer()), answer);
      expect(tester.element(pinnedAnswer()), same(answerRow));
      expect(container.read(chatMessagesProvider).map((m) => m.id), ids);
    });
  }

  testPage('a Hermes chat read with a turn sent elsewhere keeps its own '
      'turns where they were', (tester) async {
    final (container, gateway, hermes) = await pinnedHermesTurn(
      tester,
      paragraphs: 3,
    );
    final ids = container.read(chatMessagesProvider).map((m) => m.id).toList();
    final prompt = tester.getRect(pinnedPrompt());
    gateway.rows = [
      ...gateway.rows,
      {'id': 50, 'role': 'user', 'content': 'And the teapot?'},
      {'id': 51, 'role': 'assistant', 'content': 'Warmed and waiting.'},
    ];

    await readAgain(tester, gateway, hermes);
    await layOut(tester);

    expect(tester.getRect(pinnedPrompt()), prompt);
    final after = container.read(chatMessagesProvider).map((m) => m.id);
    expect(after.take(4), ids);
    expect(after, hasLength(6));
  });

  // An Open WebUI Direct turn goes through the server, which never says
  // when it reached its run: its draft is let go once the send is accepted,
  // as for any server model. Treated like a device Direct turn, it stayed
  // in the composer to be sent again.
  testPage('an Open WebUI Direct send clears its draft', (tester) async {
    final registry = DirectModelRegistry();
    final direct = registry
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'server-profile',
            name: 'Server connection',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://provider.example/v1',
            modelIdPrefix: 'server-prefix',
          ),
          [DirectRemoteModel(id: 'model', name: 'Provider model')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    final container = await compareOnPage(
      tester,
      ordinarySend: true,
      reviewer: true,
      model: direct,
      overrides: [
        directModelRegistryProvider.overrideWithValue(registry),
        // No discovery prunes the server's binding.
        directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
      ],
    );

    expect(
      container.read(directModelRegistryProvider).resolve(direct)?.source,
      DirectModelSource.openWebUi,
    );
    expect(composerText(tester), isEmpty);
  });

  // A Hermes turn gives up its words once it goes to its run. One whose new
  // session could not be made never did, and the page cleared them anyway.
  testPage('a Hermes send whose session cannot be made stands in its chat, failed', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final hermes = _NoNewSessionDesktopApi();
    final image = _dataImageUpload('before-turn.png');
    final container = await compareOnPage(
      tester,
      db: db,
      ordinarySend: true,
      newChat: true,
      model: hermesSyntheticModel(),
      overrides: [
        attachedFilesProvider.overrideWith(() => _Tray([image])),
        hermesConfigProvider.overrideWith(_DesktopHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(hermes),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
      ],
    );

    expect(hermes.sessionsAsked, 1);
    expect(hermes.turns, 0);
    final [question, answer] = container.read(chatMessagesProvider);
    expect(question.content, 'compare this');
    expect(answer.error, isNotNull);
    // Retry sends the picture again too: the box has neither.
    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);
  });

  for (final (id, reason, left) in [
    ('server-file', l10n.fileRefusalAttachedElsewhere, false),
    // Its own error names its path on the device; the notice does not.
    ('hermes-local:gone', l10n.fileRefusalFileUnreadable('pond.txt'), false),
    // Another chat is open by then: the reason is not that chat's.
    ('hermes-local:gone', l10n.fileRefusalFileUnreadable('pond.txt'), true),
  ]) {
    testPage('a Hermes send says why its file is refused, keeping both: $id${left ? ', but not in another chat' : ''}', (
      tester,
    ) async {
      const done = FileUploadStatus.completed;
      final gone = _GoneFile();
      final file = _upload('pond.txt', status: done, fileId: id, file: gone);
      final container = await compareOnPage(
        tester,
        ordinarySend: true,
        newChat: true,
        model: hermesSyntheticModel(),
        overrides: [
          attachedFilesProvider.overrideWith(() => _Tray([file])),
          hermesConfigProvider.overrideWith(_DesktopHermesConfig.new),
          hermesApiServiceProvider.overrideWithValue(_NoNewSessionDesktopApi()),
        ],
        whileSending: (container) {
          if (left) {
            container
                .read(activeConversationProvider.notifier)
                .set(
                  Conversation(
                    id: 'another',
                    title: 'Another',
                    createdAt: DateTime.utc(2026),
                    updatedAt: DateTime.utc(2026),
                  ),
                );
          }
          gone.answer.complete();
        },
      );

      expect(gone.asked, id == 'hermes-local:gone');
      expect(find.text(reason), left ? findsNothing : findsOneWidget);
      if (left) return;
      // A screen reader says it, as the words come back.
      expect(_saidAloud(reason), findsOneWidget);
      expect(composerText(tester), 'compare this');
      expect(container.read(attachedFilesProvider), [same(file)]);
      expect(container.read(chatMessagesProvider), isEmpty);
    });
  }

  // LibreChat cannot use Open WebUI's notes: the core refuses the send before
  // anything is written. The page said nothing, so Send looked dead.
  // The same of a file uploaded elsewhere, a picture's own data too.
  for (final withNote in [true, false]) {
  testPage('a LibreChat send with ${withNote ? 'a note' : 'another model\'s picture'} says why it is not sent, keeping both', (tester) async {
    final image = _dataImageUpload('pond.png');
    final libreChat = libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'Sample': <String, dynamic>{'order': 0},
      },
      models: const <String, List<String>>{
        'Sample': <String>['sample-model'],
      },
    ).single;
    // Signed in to LibreChat: the send gets as far as its context.
    final session = LibreChatSessionHandle(
      session: const LibreChatSession(
        accessToken: 'synthetic-access',
        user: LibreChatUser(id: 'lc-user'),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (current) async => current,
    );
    addTearDown(session.dispose);
    final container = await compareOnPage(
      tester,
      db: AppDatabase(NativeDatabase.memory()),
      ordinarySend: true,
      newChat: true,
      model: libreChat,
      overrides: [
        if (withNote) contextAttachmentsProvider.overrideWith(_PondNote.new),
        if (!withNote) attachedFilesProvider.overrideWith(() => _Tray([image])),
        libreChatSessionHandleProvider.overrideWithValue(session),
        libreChatStreamClientProvider.overrideWithValue(LibreChatStreamClient(
          LibreChatHttpClient(server: const LibreChatServer(baseUrl: 'https://lc.example'), session: session),
        )),
      ],
    );

    final elsewhere = l10n.fileRefusalAttachedForAnotherModel('pond.png');
    final said = withNote ? l10n.chatContextNotTaken : elsewhere;
    expect(find.text(said), findsOneWidget);
    expect(composerText(tester), 'compare this');
    expect(container.read(contextAttachmentsProvider), hasLength(withNote ? 1 : 0));
    expect(container.read(attachedFilesProvider), hasLength(withNote ? 0 : 1));
    expect(container.read(chatMessagesProvider), isEmpty);
  });
  }

  testPage('a stored Direct send clears composer text on turn 2 and retires '
      'attachments when the turn starts', (tester) async {
    final directDb = AppDatabase(NativeDatabase.memory());
    addTearDown(() => pumpDatabaseOperation(tester, directDb.close));
    final profile = DirectConnectionProfile(
      id: 'local-profile',
      name: 'Local provider',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'http://localhost:11434',
    );
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(profile, [
      DirectRemoteModel(id: 'local-model', isMultimodal: true),
    ]).single;
    final adapter = _WaitingDirectAdapter();
    final firstImage = _dataImageUpload('turn-1.png');
    final secondImage = _dataImageUpload('turn-2.png');

    final container = await compareOnPage(
      tester,
      db: AppDatabase(NativeDatabase.memory()),
      ordinarySend: true,
      online: false,
      newChat: true,
      model: model,
      directProfile: profile,
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
        directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([adapter]),
        ),
        attachedFilesProvider.overrideWith(() => _Tray([firstImage])),
      ],
    );

    await tester.runAsync(() => adapter.asked.future);
    await settle(tester);

    // Turn 1: text clears and attachment retires while stream is still open.
    expect(adapter.runs, 1);
    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);

    adapter.events
      ..add(const DirectContentDelta('First direct reply.'))
      ..add(const DirectStreamDone());
    await tester.runAsync(adapter.finish);
    await settle(tester);
    // Answered, so nothing waits in the queue.
    expect(find.text(l10n.chatQueuedSnackBar), findsNothing);

    // Turn 2 on the same stored Direct chat: text must clear and attachment
    // must retire at onTurnStarted and stay retired if the stream fails.
    adapter.prepareNextRun();
    (container.read(attachedFilesProvider.notifier) as _Tray).put(secondImage);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'second direct turn');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);
    await tester.runAsync(() => adapter.asked.future);
    await settle(tester);

    expect(adapter.runs, 2);
    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);

    adapter.events.addError(StateError('stream dropped'));
    await tester.runAsync(adapter.finish);
    await settle(tester);

    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);
  });

  testPage('a Hermes send retires attachments when the turn starts even if the '
      'stream fails', (tester) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    addTearDown(() {
      HermesLocalDocumentTrustStore.debugResetRuntimeState();
      PreferencesStore.debugReset();
    });
    final db = AppDatabase(NativeDatabase.memory());
    final hermes = _WaitingDesktopHermesApi();
    final image = _dataImageUpload('hermes-turn.png');
    final container = await compareOnPage(
      tester,
      db: db,
      ordinarySend: true,
      newChat: true,
      model: hermesSyntheticModel(),
      overrides: [
        attachedFilesProvider.overrideWith(() => _Tray([image])),
        hermesConfigProvider.overrideWith(_DesktopHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(hermes),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
      ],
    );

    await tester.runAsync(() => hermes.asked.future);
    await settle(tester);

    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);

    hermes.events.addError(StateError('hermes stream dropped'));
    await tester.runAsync(() => hermes.events.close());
    await settle(tester);

    expect(composerText(tester), isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);
  });

  testPage(
    'a Direct send rejected for an unsupported image keeps its draft and '
    'attachment',
    (tester) async {
      final directDb = AppDatabase(NativeDatabase.memory());
      addTearDown(() => pumpDatabaseOperation(tester, directDb.close));
      final existingDirect = withChatStorageProvenance(
        Conversation(
          id: 'direct-local:existing-chat',
          title: 'Existing direct chat',
          createdAt: DateTime.utc(2026, 7, 13),
          updatedAt: DateTime.utc(2026, 7, 13),
          metadata: const <String, dynamic>{'backend': 'direct'},
        ),
        ChatStorageKind.directLocal,
      );
      await tester.runAsync(
        () => directDb
            .into(directDb.chats)
            .insert(
              ChatsCompanion.insert(
                id: existingDirect.id,
                title: existingDirect.title,
                createdAt: 1,
                updatedAt: 1,
                bodySynced: const Value(true),
              ),
            ),
      );
      final profile = DirectConnectionProfile(
        id: 'text-only-profile',
        name: 'Text-only provider',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://localhost:11434',
      );
      final registry = DirectModelRegistry();
      final textOnlyModel = registry.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'text-only-model', isMultimodal: false),
      ]).single;
      final adapter = _WaitingDirectAdapter();
      final photo = _dataImageUpload('rejected-photo.png');

      final container = await compareOnPage(
        tester,
        ordinarySend: true,
        conversation: existingDirect,
        model: textOnlyModel,
        directProfile: profile,
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          directLocalDatabaseProvider.overrideWithValue(directDb),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
          directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
          attachedFilesProvider.overrideWith(() => _Tray([photo])),
        ],
      );

      expect(adapter.runs, 0);
      expect(composerText(tester), 'compare this');
      expect(container.read(attachedFilesProvider), [same(photo)]);
      expect(container.read(chatMessagesProvider), isEmpty);
      expect(find.text(l10n.fileRefusalModelReadsNoImages), findsOneWidget);
    },
  );
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

class _Models extends Models {
  _Models([this.list]);

  /// The list as the server gives it, once it does; Alpha alone when unset.
  final Future<List<Model>>? list;

  @override
  Future<List<Model>> build() async =>
      list ?? const [Model(id: 'alpha', name: 'Alpha')];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _Selected extends SelectedModel {
  _Selected(this.model, {this.picked = true});

  final Model? model;

  /// False for a chat with no model picked yet.
  final bool picked;

  @override
  Model? build() =>
      picked ? model ?? const Model(id: 'alpha', name: 'Alpha') : null;
}

/// The sign-in session, which a test replaces as another account signs in.
final _signIn = NotifierProvider<_SignIn, Object>(_SignIn.new);

class _SignIn extends Notifier<Object> {
  @override
  Object build() => Object();

  void another() => state = Object();
}

class _DesktopHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
    mode: HermesBackendMode.desktopGateway,
  );
}

/// A Desktop Gateway whose new sessions cannot be made: the turn fails
/// before Hermes has its words.
class _NoNewSessionDesktopApi extends HermesApiService
    implements HermesDesktopTurnService {
  _NoNewSessionDesktopApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test',
          mode: HermesBackendMode.desktopGateway,
        ),
        dio: Dio(),
      );

  var sessionsAsked = 0;
  var turns = 0;

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async {
    sessionsAsked++;
    throw StateError('Hermes could not open a session.');
  }

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    turns++;
    return const HermesResponseStream(events: Stream.empty());
  }
}

class _WaitingDesktopHermesApi extends HermesApiService
    implements HermesDesktopTurnService {
  _WaitingDesktopHermesApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test',
          mode: HermesBackendMode.desktopGateway,
        ),
        dio: Dio(),
      );

  final events = StreamController<HermesRunEvent>();
  final asked = Completer<void>();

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
  }) async {
    if (!asked.isCompleted) asked.complete();
    return HermesResponseStream(events: events.stream);
  }
}

/// A Desktop Gateway whose turn streams [events].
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

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A legacy Desktop Gateway for `desktop-session-1` whose transcript is
/// [rows], with integer ids as Hermes sends them.
final class _ReloadingGateway implements HttpClientAdapter {
  _ReloadingGateway() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': {}},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      final id = frame['id'];
      if (id == null) return;
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': frame['method'] == 'session.resume'
                ? {
                    'session_id': 'rt-1',
                    'stored_session_id': 'desktop-session-1',
                    'running': false,
                  }
                : const <String, Object?>{},
          }),
        ),
      );
    });
  }

  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  List<Map<String, dynamic>> rows = const [];

  /// Completes once the transcript was read.
  final read = Completer<void>();

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    Object body = <String, Object?>{};
    if (path == '/api/status') {
      body = {'auth_required': false, 'gateway_running': true};
    } else if (path == '/api/sessions/desktop-session-1/messages') {
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {'messages': rows.skip(offset).toList()};
      if (!read.isCompleted) read.complete();
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  HermesDesktopApiService service() {
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example.test',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(
          legacyToken: 'session-token',
        ),
      ),
      dio: Dio()..httpClientAdapter = this,
      rpc: HermesDesktopRpcClient(
        channelFactory: (_, _, {httpClient}) => channel,
      ),
      gatewayStartRetryDelays: const [Duration.zero],
    );
    addTearDown(() async {
      service.close();
      await incoming.close();
    });
    return service;
  }
}
