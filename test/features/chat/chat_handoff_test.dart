import 'dart:convert';

import 'package:conduit/features/chat/services/chat_handoff_host.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/flutter_ui_requests.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_handoff_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _general = Model(id: 'general', name: 'General');
const _coder = Model(id: 'coder', name: 'Code Assistant');

void main() {
  testWidgets('the native question names the model and returns the answer', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: NavigationService.navigatorKey,
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(),
      ),
    );

    for (final (button, answer) in [
      ('Stay Here', false),
      ('Start New Chat', true),
    ]) {
      final asked = confirmChatHandoff(
        const FlutterUiRequests(),
        'Code Assistant',
      );
      await tester.pumpAndSettle();
      expect(find.text('Switch to Code Assistant?'), findsOneWidget);
      expect(
        find.text(
          'Your server suggests continuing in a new chat with Code '
          'Assistant. Any suggested message waits in the composer until '
          'you send it.',
        ),
        findsOneWidget,
      );

      // A stray tap outside is not an answer.
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text('Switch to Code Assistant?'), findsOneWidget);

      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
      expect(await asked, answer);
      expect(find.text('Switch to Code Assistant?'), findsNothing);
    }
  });

  testWidgets('agreeing fills a new chat composer and sends nothing', (
    tester,
  ) async {
    final sent = <String>[];
    final container = await _pumpChat(tester, onSend: sent.add);
    container.read(attachedFilesProvider.notifier).addRemoteFile(_report);
    final reply = container
        .read(chatHandoffCoordinatorProvider)
        .handle(
          chatId: 'chat-1',
          messageId: 'message-1',
          data: const {'model_id': 'coder', 'prompt': 'Review this diff'},
        );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Start New Chat'));
    await tester.pumpAndSettle();

    expect(await reply, {'handled': true});
    expect(_composerText(tester), 'Review this diff');
    expect(sent, isEmpty);
    expect(container.read(activeConversationProvider), isNull);
    expect(container.read(chatMessagesProvider), isEmpty);
    expect(container.read(selectedModelProvider), _coder);
    // Its file waits with the chat it was added in, as its words do.
    final box = container.read(attachedFilesProvider.notifier);
    expect(container.read(attachedFilesProvider), isEmpty);
    expect(box.everywhere.single.fileId, 'file-1');
  });

  testWidgets(
    'agreeing puts the prompt in the new chat on the same frame and keeps the source draft',
    (tester) async {
      final database = AppDatabase(NativeDatabase.memory());
      try {
        await tester.runAsync(
          () => database
              .into(database.chats)
              .insert(
                ChatsCompanion.insert(
                  id: 'chat-1',
                  title: 'Routing',
                  createdAt: 1,
                  updatedAt: 1,
                ),
              ),
        );
        final sent = <String>[];
        final container = await _pumpChat(
          tester,
          onSend: sent.add,
          database: database,
        );
        await tester.enterText(
          find.byType(TextField),
          'Existing source draft',
        );
        await tester.pumpAndSettle();

        final reply = container
            .read(chatHandoffCoordinatorProvider)
            .handle(
              chatId: 'chat-1',
              messageId: 'message-1',
              data: const {'model_id': 'coder', 'prompt': 'Review this diff'},
            );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Start New Chat'));
        // Advance a single immediate frame (0ms) so the dialog animation frame
        // runs build() and post-frame callbacks before any fallback timer fires.
        await tester.pump();
        await tester.pumpAndSettle();

        expect(await reply, {'handled': true});
        expect(_composerText(tester), 'Review this diff');
        final sourceDraft = await tester.runAsync(
          () => database.composerDraftsDao.readDraft('chat', 'chat-1'),
        );
        final destinationDraft = await tester.runAsync(
          () => database.composerDraftsDao.readDraft('new:', ''),
        );
        expect(
          (jsonDecode(sourceDraft!.content) as Map<String, dynamic>)['text'],
          'Existing source draft',
        );
        expect(
          (jsonDecode(destinationDraft!.content)
              as Map<String, dynamic>)['text'],
          'Review this diff',
        );

        container
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: 'chat-1',
                title: 'Routing',
                createdAt: DateTime(2026),
                updatedAt: DateTime(2026),
              ),
            );
        await tester.pump();
        await tester.pumpAndSettle();
        expect(_composerText(tester), 'Existing source draft');

        container.read(activeConversationProvider.notifier).clear();
        await tester.pump();
        await tester.pumpAndSettle();
        expect(_composerText(tester), 'Review this diff');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(database.close);
      }
    },
  );

  for (final folder in [null, 'folder-1']) {
    testWidgets('prefill survives default-model settlement from Hermes to Open WebUI on a '
        'new chat${folder == null ? '' : ' that goes to a folder'}', (tester) async {
      final database = AppDatabase(NativeDatabase.memory());
      try {
        await tester.runAsync(
          () => database
              .into(database.chats)
              .insert(
                ChatsCompanion.insert(
                  id: 'chat-1',
                  title: 'Routing',
                  createdAt: 1,
                  updatedAt: 1,
                ),
              ),
        );
        final container = await _pumpChat(
          tester,
          onSend: (_) {},
          database: database,
        );
        container
            .read(selectedModelProvider.notifier)
            .set(hermesSyntheticModel());
        await tester.pumpAndSettle();

        // Simulate startNewChat() clearing the active chat before its async
        // default-model restore completes: prefill fires while selectedModel is
        // still Hermes, then default resolution switches to Open WebUI before
        // the frame's post-frame callback runs.
        container.read(activeConversationProvider.notifier).clear();
        if (folder != null) {
          container.read(pendingFolderIdProvider.notifier).fileIn(folder);
        }
        container
            .read(prefilledInputTextProvider.notifier)
            .set('Shared prompt');
        container.read(selectedModelProvider.notifier).set(_general);
        await tester.pump();
        await tester.pumpAndSettle();

        expect(_composerText(tester), 'Shared prompt');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(database.close);
      }
    });
  }

  for (final picked in [false, true]) {
    testWidgets(
      picked
          ? 'a model the person picks after a prefill leaves it behind'
          : 'a prefill follows a default model that lands after it is applied',
      (tester) async {
        final database = AppDatabase(NativeDatabase.memory());
        try {
          final container = await _pumpChat(
            tester,
            onSend: (_) {},
            database: database,
          );
          container
              .read(selectedModelProvider.notifier)
              .set(hermesSyntheticModel());
          container.read(activeConversationProvider.notifier).clear();
          await tester.pumpAndSettle();

          container
              .read(prefilledInputTextProvider.notifier)
              .set('Shared prompt');
          await tester.pump();
          await tester.pumpAndSettle();
          expect(_composerText(tester), 'Shared prompt');

          container.read(isManualModelSelectionProvider.notifier).set(picked);
          container.read(selectedModelProvider.notifier).set(_general);
          await tester.pump();
          await tester.pumpAndSettle();

          if (picked) {
            expect(_composerText(tester), isEmpty);
            return;
          }
          expect(_composerText(tester), 'Shared prompt');
          final draft = await tester.runAsync(
            () => database.composerDraftsDao.readDraft('new:', ''),
          );
          expect(
            (jsonDecode(draft!.content) as Map<String, dynamic>)['text'],
            'Shared prompt',
          );

          // Picking Hermes again leaves the prompt here, and the Hermes new
          // chat it left is empty rather than holding a stale copy.
          container.read(isManualModelSelectionProvider.notifier).set(true);
          container
              .read(selectedModelProvider.notifier)
              .set(hermesSyntheticModel());
          await tester.pump();
          await tester.pumpAndSettle();
          expect(_composerText(tester), isEmpty);
          final kept = await tester.runAsync(
            () => database.composerDraftsDao.readDraft('new:', ''),
          );
          expect(
            (jsonDecode(kept!.content) as Map<String, dynamic>)['text'],
            'Shared prompt',
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await tester.runAsync(database.close);
        }
      },
    );
  }

  testWidgets('what is shared behind another share goes below what the user '
      'made of the first, and alone once that is gone', (tester) async {
    final container = await _pumpChat(tester, onSend: (_) {});
    Future<void> take(IncomingShare share, {IncomingShare? after}) async {
      final result = await container
          .read(shareImportProvider)
          .process(
            share,
            after: after,
            attachmentsAvailable: () => true,
            uploads: () => throw StateError('No files here.'),
          );
      expect(result, SharedPayloadProcessResult.processed);
      await tester.pump();
      await tester.pumpAndSettle();
    }

    const tides = IncomingShare(text: 'The tide list.');
    const lamps = IncomingShare(text: 'The lamp list.');
    const nets = IncomingShare(text: 'The net list.');
    await take(tides);
    expect(_composerText(tester), 'The tide list.');
    await tester.enterText(find.byType(TextField), 'Tides, but shorter.');
    await take(lamps, after: tides);
    expect(_composerText(tester), 'Tides, but shorter.\n\nThe lamp list.');

    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    await take(nets, after: lamps);
    expect(_composerText(tester), 'The net list.');
  });

  testWidgets('a text shared later goes below one that is still unsent, in the '
      'same new chat, and alone once that one is gone', (tester) async {
    final database = AppDatabase(NativeDatabase.memory());
    try {
      final container = await _pumpChat(
        tester,
        onSend: (_) {},
        database: database,
      );
      Future<void> settle() async {
        for (var i = 0; i < 5; i++) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pumpAndSettle();
        }
      }

      Future<void> take(String words) async {
        await container
            .read(shareImportProvider)
            .process(
              IncomingShare(text: words),
              attachmentsAvailable: () => true,
              uploads: () => throw StateError('No files here.'),
            );
        await settle();
      }

      final chats = container.read(activeConversationProvider.notifier)
        ..clear();
      await settle();
      await tester.enterText(find.byType(TextField), 'My own.');
      await settle();

      // The user's own words stay out of it.
      await take('The tide list.');
      expect(_composerText(tester), 'The tide list.');
      final picks = container.read(chatPicksSessionProvider.notifier);
      final chat = picks.conversation;
      await take('The lamp list.');
      expect(_composerText(tester), 'The tide list.\n\nThe lamp list.');
      expect(picks.conversation, same(chat));

      // Nor does another chat looked at in between change that, and what was
      // picked for it is there again.
      container.read(isManualModelSelectionProvider.notifier).set(true);
      container.read(selectedModelProvider.notifier).set(_coder);
      container.read(webSearchEnabledProvider.notifier).set(true);
      container.read(selectedToolIdsProvider.notifier).set(['tides']);
      container
          .read(pendingOpenWebUiChatSettingsProvider.notifier)
          .replace({'system': 'Be brief.'});
      final other = Conversation(
        id: 'chat-1',
        title: 'Routing',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );
      void open() {
        container.read(draftBoxesProvider).opening(other);
        clearSelectedFiltersForConversationBoundary(container);
        chats.set(other);
        container.read(selectedModelProvider.notifier).set(_general);
        container.read(selectedToolIdsProvider.notifier).set([]);
      }

      open();
      await settle();
      expect(container.read(webSearchEnabledProvider), isFalse);
      await take('The net list.');
      expect(
        _composerText(tester),
        'The tide list.\n\nThe lamp list.\n\nThe net list.',
      );
      expect(container.read(selectedModelProvider), _coder);
      expect(container.read(webSearchEnabledProvider), isTrue);
      expect(container.read(selectedToolIdsProvider), ['tides']);
      expect(container.read(pendingOpenWebUiChatSettingsProvider), {
        'system': 'Be brief.',
      });

      // A handoff's goes below them as well, with its own model.
      open();
      await settle();
      final reply = container
          .read(chatHandoffCoordinatorProvider)
          .handle(
            chatId: 'chat-1',
            messageId: 'message-1',
            data: const {'model_id': 'coder', 'prompt': 'Review this diff'},
          );
      await settle();
      await tester.tap(find.text('Start New Chat'));
      await settle();
      expect(await reply, {'handled': true});
      expect(
        _composerText(tester),
        'The tide list.\n\nThe lamp list.\n\nThe net list.\n\n'
        'Review this diff',
      );
      expect(container.read(webSearchEnabledProvider), isFalse);

      // Emptied, the user's own words are back, and the next one is alone.
      await tester.enterText(find.byType(TextField), '');
      await settle();
      expect(_composerText(tester), 'My own.');
      await take('The sail list.');
      expect(_composerText(tester), 'The sail list.');
      expect(picks.conversation, isNot(same(chat)));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(database.close);
    }
  });

  testWidgets('declining leaves the chat and composer as they were', (
    tester,
  ) async {
    final sent = <String>[];
    final container = await _pumpChat(tester, onSend: sent.add);
    container.read(attachedFilesProvider.notifier).addRemoteFile(_report);
    await tester.enterText(find.byType(TextField), 'My own draft');
    final reply = container
        .read(chatHandoffCoordinatorProvider)
        .handle(
          chatId: 'chat-1',
          messageId: 'message-1',
          data: const {'model_id': 'coder', 'prompt': 'Review this diff'},
        );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Stay Here'));
    await tester.pumpAndSettle();

    expect(await reply, {'handled': false, 'reason': 'declined'});
    expect(_composerText(tester), 'My own draft');
    expect(sent, isEmpty);
    expect(container.read(activeConversationProvider)?.id, 'chat-1');
    expect(container.read(selectedModelProvider), _general);
    expect(container.read(attachedFilesProvider), hasLength(1));
  });
}

final _report = FileInfo(
  id: 'file-1',
  filename: 'report.pdf',
  originalFilename: 'report.pdf',
  size: 1024,
  mimeType: 'application/pdf',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

String _composerText(WidgetTester tester) =>
    tester.widget<TextField>(find.byType(TextField)).controller!.text;

/// The composer on chat-1 with General selected, answering handoffs with the
/// app's own question and opener.
Future<ProviderContainer> _pumpChat(
  WidgetTester tester, {
  required ValueChanged<String> onSend,
  AppDatabase? database,
}) async {
  final api = _Api();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (database != null) ...[
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWithValue(database),
        ],
        selectedModelProvider.overrideWith(_SeededSelectedModel.new),
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue('token'),
        isAuthenticatedProvider2.overrideWithValue(true),
        appSettingsProvider.overrideWith(_Settings.new),
        isChatStreamingProvider.overrideWithValue(false),
        // No reply runs and no question waits for one. The real provider
        // reads the transcript, whose notifier closes chat-1 here: this scope
        // has no signed-in account database.
        chatMainAnswerActiveProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        chatHandoffCoordinatorProvider.overrideWith(
          (ref) => ChatHandoffCoordinator(
            claimActiveChat: (chatId) =>
                ref.read(activeConversationProvider)?.id == chatId
                ? () => true
                : null,
            findModel: (modelId) async =>
                openWebUiHandoffModel(const [_general, _coder], modelId),
            confirm: (modelName) =>
                confirmChatHandoff(const FlutterUiRequests(), modelName),
            open: (model, prompt) => openChatHandoff(ref, model, prompt),
          ),
        ),
      ],
      child: MaterialApp(
        navigatorKey: NavigationService.navigatorKey,
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ModernChatInput(onSendMessage: onSend)),
      ),
    ),
  );
  await tester.pump();
  return ProviderScope.containerOf(
    tester.element(find.byType(ModernChatInput)),
  );
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(sendOnEnter: true);
}

final class _SeededSelectedModel extends SelectedModel {
  @override
  Model build() => _general;
}

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'chat-1',
    title: 'Routing',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  );
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}
