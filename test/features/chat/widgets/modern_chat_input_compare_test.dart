import 'dart:async';
import 'dart:io';

import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit/features/chat/providers/message_box_providers.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

/// The composer's "Compare models" command, from the overflow menu through the
/// setup sheet to the host's answer about whether the turn was admitted. What
/// the composer does with the draft depends on that answer and on who owns the
/// composer when it arrives.
///
/// Turns are admitted by the real [durableCompareSend] into an in-memory
/// database, so the committed turn, its chat and a new chat's remap to a server
/// id are what production produces. Only the server drain is held or quiet.
void main() {
  const alpha = Model(id: 'alpha', name: 'Alpha');
  const beta = Model(id: 'beta', name: 'Beta');
  const draft = 'compare this';
  final l10n = AppLocalizationsEn();

  late AppDatabase db;
  late _DrainEngine engine;
  late List<({String text, List<String> models})> sends;
  late List<String> ordinarySends;
  late _SignInEpoch signIn;
  ProviderContainer? open;

  setUpAll(useTemporaryFolder);

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    engine = _DrainEngine();
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  /// Pumps the composer on [chatId]'s page, or on a new chat when it is null.
  /// [host] replaces the real admission with a canned answer.
  Future<ProviderContainer> pump(
    WidgetTester tester, {
    String? chatId = 'chat-a',
    Future<ChatSendPlaceholderHandle?> Function()? host,
    Future<ChatSendPlaceholderHandle?> Function(
      String,
      MediaAttachmentOwnershipSnapshot,
      void Function(ChatSendPlaceholderHandle),
    )?
    draftHost,
    bool hostsComparison = true,
    List<Model>? savedComparison,
    ComposerDraftContext? draftContext,
    NotifierProvider<_Streaming, bool>? streaming,
    void Function()? stop,
  }) async {
    sends = [];
    ordinarySends = [];
    if (chatId != null) {
      await tester.runAsync(() => _seedChat(db, chatId));
    }
    final container = ProviderContainer(
      // A failed provider's retry is a timer that would outlive the test.
      retry: (_, _) => null,
      overrides: [
        if (draftContext != null)
          composerDraftContextProvider.overrideWithValue(draftContext),
        selectedModelProvider.overrideWith(() => _Selected(alpha)),
        activeConversationProvider.overrideWith(
          () => _Active(chatId == null ? null : _stored(chatId)),
        ),
        modelsProvider.overrideWith(() => _Models(const [alpha, beta])),
        apiServiceProvider.overrideWithValue(_api()),
        appDatabaseProvider.overrideWith((ref) => db),
        chatMessagesProvider.overrideWith(_Messages.new),
        syncEngineProvider.overrideWith(() => engine),
        reviewerModeProvider.overrideWithValue(false),
        isOnlineProvider.overrideWithValue(true),
        temporaryChatEnabledProvider.overrideWith(_NotTemporary.new),
        webSearchEnabledProvider.overrideWith(_WebSearchOff.new),
        imageGenerationEnabledProvider.overrideWith(_ImageGenerationOff.new),
        authTokenProvider3.overrideWithValue('token'),
        isAuthenticatedProvider2.overrideWithValue(true),
        appSettingsProvider.overrideWith(_AdvancedSettings.new),
        if (streaming == null)
          isChatStreamingProvider.overrideWithValue(false)
        else ...[
          isChatStreamingProvider.overrideWith((ref) => ref.watch(streaming)),
          isOwnChatStreamingProvider.overrideWith(
            (ref) => ref.watch(streaming),
          ),
        ],
        if (stop != null) stopGenerationProvider.overrideWithValue(stop),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        comparisonCommandAvailableProvider.overrideWithValue(true),
        folderDraftComparisonModelsProvider.overrideWithValue(savedComparison),
        personalizationSettingsProvider.overrideWith(_Personalization.new),
        directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_signInEpoch),
        ),
      ],
    );
    open = container;
    signIn = container.read(_signInEpoch.notifier);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: ordinarySends.add,
              onSendDraft: draftHost,
              onCompareSend: hostsComparison
                  ? (text, models, _, onPrepared) async {
                      sends.add((
                        text: text,
                        models: [for (final m in models) m.id],
                      ));
                      if (host != null) return host();
                      final handles = await durableCompareSend(
                        container,
                        text,
                        null,
                        models: models,
                        onAssistantPlaceholderCreated: onPrepared,
                      );
                      return handles.first;
                    }
                  : null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return container;
  }

  String composerText(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  /// Runs the real command: overflow menu, "Compare models", a second model in
  /// the setup sheet, then Compare. The admission is then in flight.
  Future<void> compare(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    await tester.tap(find.text(l10n.chatCompareModelsAction));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey<String>('comparison-slot-1')));
    await settle(tester);
    await tester.tap(find.text('Beta'));
    await settle(tester);
    await tester.tap(
      find.widgetWithText(ElevatedButton, l10n.chatCompareStart),
    );
    await tester.pump();
    await settle(tester);
  }

  /// Compares [draft] with the drain held: the turn is committed and the
  /// composer is still waiting for the host's answer.
  Future<void> compareWhileCommitting(WidgetTester tester) async {
    engine.hold();
    await tester.enterText(find.byType(TextField), draft);
    await compare(tester);
    await tester.runAsync(() => engine.reachedDrain);
    await tester.pump();
    expect(composerText(tester), isEmpty);
  }

  Future<void> finishCommit(WidgetTester tester) async {
    engine.release();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await settle(tester);
  }

  /// A widget test that unmounts the composer and disposes its providers before
  /// it ends: a committed turn leaves a streaming placeholder whose task poll
  /// is a timer the framework would otherwise find still pending.
  void composerTest(
    String description,
    Future<void> Function(WidgetTester tester) body,
  ) {
    testWidgets(description, (tester) async {
      open = null;
      try {
        await body(tester);
      } finally {
        // Dropping the streaming placeholders and finishing the stream ends the
        // task poll they started.
        open?.read(chatMessagesProvider.notifier)
          ?..clearMessages()
          ..finishStreaming();
        await tester.pumpWidget(const SizedBox.shrink());
        open?.dispose();
        // Let query subscriptions cancel before closing native SQLite.
        await tester.pump(const Duration(milliseconds: 1));
        // Input persistence uses native SQLite. Drain it outside FakeAsync before
        // the owning account database closes.
        await tester.runAsync(db.close);
      }
    });
  }

  Future<void> recording(
    WidgetTester tester,
    ProviderContainer container,
    String id,
  ) async {
    await settle(tester);
    await pumpDatabaseOperation(tester, () async {
      final owner = container.read(composerDraftContextProvider);
      final writer = await owner.store!.recordings.begin(
        id: id,
        scope: owner.scope,
        chatId: owner.chatId,
        onFailure: () => fail('Unexpected recording write failure'),
      );
      writer.add(Uint8List.fromList([1, 0, 2, 0]));
      await writer.close();
    });
    await settle(tester);
  }

  /// The composer with a chat whose answer runs once `answers` says so, and
  /// the stops asked for. Its host stores what is sent, but answers [command]
  /// itself.
  Future<
    ({
      ProviderContainer container,
      Future<void> Function(bool value) answers,
      List<void> stops,
    })
  >
  withStop(WidgetTester tester, {String? command}) async {
    final streaming = NotifierProvider<_Streaming, bool>(_Streaming.new);
    final stops = <void>[];
    late ProviderContainer container;
    container = await pump(
      tester,
      streaming: streaming,
      stop: () => stops.add(null),
      draftHost: (text, _, onPrepared) async {
        if (text == command) return null;
        ChatSendPlaceholderHandle? committed;
        await durableSend(
          container,
          text,
          null,
          onAssistantPlaceholderCreated: (handle) {
            onPrepared(handle);
            committed = handle;
          },
        );
        return committed;
      },
    );
    return (
      container: container,
      answers: (value) async {
        container.read(streaming.notifier).set(value);
        await tester.pump();
      },
      stops: stops,
    );
  }

  Future<Offset> sendText(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
    final place = tester.getCenter(
      find.byKey(const ValueKey('primary-btn-send')),
    );
    await tester.tapAt(place);
    return place;
  }

  // Android tells of accessible navigation once any service reads the screen.
  for (final service in [false, true]) {
    composerTest('a press on Stop just after it took Send\'s place is not a '
        'Stop${service ? ', also while a service reads the screen' : ''}', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(accessibleNavigation: service);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final (container: _, :answers, :stops) = await withStop(tester);
      final stop = find.byKey(const ValueKey('primary-btn-stop'));

      for (final answer in [1, 2]) {
        final place = await sendText(tester, 'Two lanterns');
        await answers(true);
        stops.clear();
        await tester.tapAt(place);
        await tester.pump(const Duration(milliseconds: 490));
        await tester.tapAt(place);
        expect(stops, isEmpty, reason: '$answer');
        // A key pressed on the button is meant for it.
        Focus.of(
          tester.element(
            find.descendant(of: stop, matching: find.byIcon(Icons.stop)),
          ),
        ).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        expect(stops, hasLength(1), reason: 'a key, answer $answer');
        // So is a screen reader's activation.
        tester.semantics.tap(find.semantics.byLabel('Stop Generating'));
        expect(stops, hasLength(2), reason: 'a screen reader, answer $answer');
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tapAt(place);
        expect(stops, hasLength(3), reason: 'answer $answer');
        await settle(tester);
        await answers(false);
        await settle(tester);
      }

      // Nothing was sent for this one: it ran when the chat came up.
      await answers(true);
      stops.clear();
      await tester.tap(stop);
      expect(stops, hasLength(1), reason: 'an answer that ran already');
    });
  }

  for (final drawn in [false, true]) {
    composerTest('another chat\'s answer is stopped at once after a send'
        '${drawn ? ' whose own Stop was there' : ''}', (tester) async {
      final (:container, :answers, :stops) = await withStop(tester);
      final place = await sendText(tester, 'Two lanterns');
      if (drawn) {
        await answers(true);
        await tester.tapAt(place);
        expect(stops, isEmpty);
      }
      container
          .read(activeConversationProvider.notifier)
          .set(_stored('chat-b'));
      await answers(true);
      await tester.tap(find.byKey(const ValueKey('primary-btn-stop')));
      expect(stops, hasLength(1));
    });
  }

  composerTest('a command the app answers itself is no message: an answer '
      'that begins after it is stopped at once', (tester) async {
    final (container: _, :answers, :stops) = await withStop(
      tester,
      command: '/stop',
    );
    await sendText(tester, '/stop');
    await answers(true);
    await tester.tap(find.byKey(const ValueKey('primary-btn-stop')));
    expect(stops, hasLength(1));
  });

  composerTest('a comparison that is not stored yet is in its chat\'s draft, for '
      'when the app ends', (tester) async {
    final admission = Completer<ChatSendPlaceholderHandle?>();
    await pump(tester, host: () => admission.future);
    await tester.enterText(find.byType(TextField), draft);
    await compare(tester);
    expect(sends, hasLength(1));
    expect(
      await pumpDatabaseOperation(
        tester,
        () => ComposerDraftStore(db).read('chat', 'chat-a'),
      ),
      contains(draft),
    );
    admission.complete(null);
    await settle(tester);
  });

  composerTest('a refused ordinary send retains its text and audio draft', (
    tester,
  ) async {
    final admission = Completer<ChatSendPlaceholderHandle?>();
    final container = await pump(
      tester,
      draftHost: (_, _, _) => admission.future,
    );
    await recording(tester, container, 'first-recording');
    await tester.enterText(find.byType(TextField), 'Keep this unsent input');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);
    admission.complete(null);
    await settle(tester);
    expect(composerText(tester), 'Keep this unsent input');
    expect(
      await pumpDatabaseOperation(
        tester,
        () => db.composerRecordingsDao.readPcm('first-recording'),
      ),
      [1, 0, 2, 0],
    );
  });

  composerTest('a message that failed stands in its chat, not in the box '
      'too', (tester) async {
    late ProviderContainer container;
    container = await pump(
      tester,
      draftHost: (text, _, onPrepared) async {
        await durableSend(
          container,
          text,
          null,
          onAssistantPlaceholderCreated: onPrepared,
        );
        return null;
      },
    );
    await recording(tester, container, 'sent-recording');
    await tester.enterText(find.byType(TextField), 'Four tiles');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.enterText(find.byType(TextField), 'Five tiles');
    await settle(tester);

    expect(
      container.read(chatMessagesProvider).map((message) => message.content),
      contains('Four tiles'),
    );
    expect(composerText(tester), 'Five tiles');
    final stored = await pumpDatabaseOperation(
      tester,
      () => ComposerDraftStore(db).read('chat', 'chat-a'),
    );
    expect(stored, contains('Five tiles'));
    expect(stored, isNot(contains('Four tiles')));
    expect(
      await pumpDatabaseOperation(
        tester,
        () => db.composerRecordingsDao.readPcm('sent-recording'),
      ),
      isEmpty,
    );
  });

  composerTest('a comparison refused before it has made its chat is in the new '
      'chat it was written in, not in a temporary one shown by then', (
    tester,
  ) async {
    final refused = Completer<ChatSendPlaceholderHandle?>();
    late ProviderContainer container;
    container = await pump(
      tester,
      chatId: null,
      draftHost: (text, _, onPrepared) async {
        await expectLater(
          durableCompareSend(
            container,
            text,
            null,
            models: const [alpha, beta],
            onAssistantPlaceholderCreated: (handle) {
              onPrepared(handle);
              throw StateError('Refused');
            },
          ),
          throwsStateError,
        );
        return refused.future;
      },
    );
    await settle(tester);
    final origin = container.read(composerDraftContextProvider);
    expect(origin.temporary, isFalse);
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    await settle(tester);
    refused.complete(null);
    await settle(tester);

    expect(container.read(composerDraftContextProvider).temporary, isTrue);
    expect(composerText(tester), isEmpty);
    expect(
      await pumpDatabaseOperation(
        tester,
        () => ComposerDraftStore(db).read(origin.scope, origin.chatId),
      ),
      contains(draft),
    );
  });

  composerTest('a send goes out though the draft\'s saved recordings cannot be '
      'read', (tester) async {
    await tester.runAsync(
      () => db.customStatement(
        'ALTER TABLE composer_recordings RENAME TO unreadable',
      ),
    );
    late ProviderContainer container;
    container = await pump(
      tester,
      draftHost: (text, _, onPrepared) async {
        ordinarySends.add(text);
        ChatSendPlaceholderHandle? committed;
        await durableSend(
          container,
          text,
          null,
          onAssistantPlaceholderCreated: (handle) {
            onPrepared(handle);
            committed = handle;
          },
        );
        return committed;
      },
    );
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'Four tiles');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);

    expect(ordinarySends, ['Four tiles']);
    expect(composerText(tester), isEmpty);
    expect(find.text(l10n.recordingDiscardFailed), findsOneWidget);
  });

  composerTest('a taken send clears the message box before its recordings are '
      'looked up, and then discards them', (tester) async {
    final recordings = _HeldLookUp(db);
    late ProviderContainer container;
    container = await pump(
      tester,
      draftContext: (
        owner: (
          backend: 'account',
          account: 'kiln',
          principal: 'me',
          session: null,
        ),
        scope: 'chat',
        chatId: 'chat-a',
        store: _DraftsWith(db, recordings),
        temporary: false,
      ),
      draftHost: (text, _, onPrepared) async {
        ChatSendPlaceholderHandle? committed;
        await durableSend(
          container,
          text,
          null,
          onAssistantPlaceholderCreated: (handle) {
            onPrepared(handle);
            committed = handle;
          },
        );
        return committed;
      },
    );
    await recording(tester, container, 'sent-recording');
    await tester.enterText(find.byType(TextField), 'Four tiles');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);
    expect(composerText(tester), isEmpty);

    recordings.answer.complete();
    await settle(tester);
    expect(
      await pumpDatabaseOperation(
        tester,
        () => db.composerRecordingsDao.readPcm('sent-recording'),
      ),
      isEmpty,
    );
  });

  composerTest(
    'an accepted typed send retires untranscribed draft audio and preserves newer input',
    (tester) async {
      final admission = Completer<void>();
      late ProviderContainer container;
      container = await pump(
        tester,
        draftHost: (text, _, onPrepared) async {
          await admission.future;
          ChatSendPlaceholderHandle? committed;
          await durableSend(
            container,
            text,
            null,
            onAssistantPlaceholderCreated: (handle) {
              onPrepared(handle);
              committed = handle;
            },
          );
          return committed;
        },
      );
      await recording(tester, container, 'sent-recording');
      await tester.enterText(find.byType(TextField), 'Send the first input');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await settle(tester);
      await tester.enterText(find.byType(TextField), 'Keep the newer input');
      await recording(tester, container, 'new-recording');
      admission.complete();
      await settle(tester);
      expect(composerText(tester), 'Keep the newer input');
      expect(
        await pumpDatabaseOperation(
          tester,
          () => db.composerRecordingsDao.readPcm('sent-recording'),
        ),
        isEmpty,
      );
      expect(
        await pumpDatabaseOperation(
          tester,
          () => db.composerRecordingsDao.readPcm('new-recording'),
        ),
        [1, 0, 2, 0],
      );
    },
  );

  composerTest('a shared text goes out with what was recorded since it came, '
      'and the draft under it keeps its own recording', (tester) async {
    late ProviderContainer container;
    container = await pump(
      tester,
      draftHost: (text, _, onPrepared) async {
        ordinarySends.add(text);
        ChatSendPlaceholderHandle? committed;
        await durableSend(
          container,
          text,
          null,
          onAssistantPlaceholderCreated: (handle) {
            onPrepared(handle);
            committed = handle;
          },
        );
        return committed;
      },
    );
    await tester.enterText(find.byType(TextField), 'My draft');
    await recording(tester, container, 'draft-recording');
    container.read(prefilledInputTextProvider.notifier).set('Shared');
    await settle(tester);
    expect(composerText(tester), 'Shared');
    await recording(tester, container, 'shared-recording');
    // Not in the millisecond in which the text came.
    await pumpDatabaseOperation(
      tester,
      () => db.customStatement(
        'UPDATE composer_recordings SET created_at = created_at + 1000 '
        "WHERE id = 'shared-recording'",
      ),
    );
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);

    expect(ordinarySends, ['Shared']);
    Future<List<int>> audio(String id) => pumpDatabaseOperation(
      tester,
      () => db.composerRecordingsDao.readPcm(id),
    );
    expect(await audio('draft-recording'), isNotEmpty);
    expect(await audio('shared-recording'), isEmpty);
  });

  composerTest('no caret blinks in the field while the + panel stands in '
      'for the keyboard', (tester) async {
    await pump(tester);
    await tester.tap(find.byType(TextField));
    await tester.pump();
    Color? caret() =>
        tester.widget<TextField>(find.byType(TextField)).cursorColor;
    expect(caret(), isNull);

    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    expect(caret()?.a, 0);

    // Back to the keyboard: the caret returns.
    await tester.tap(find.byType(TextField));
    await settle(tester);
    expect(caret(), isNull);
  });

  composerTest('a screen that cannot admit a comparison offers no Compare '
      'models command', (tester) async {
    await pump(tester, hostsComparison: false);

    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);

    expect(find.text(l10n.chatCompareModelsAction), findsNothing);
  });

  composerTest('Compare models opens a sheet, so it shows a chevron, and waits '
      'for a message before it can be chosen', (tester) async {
    await pump(tester);

    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    final row = find.ancestor(
      of: find.text(l10n.chatCompareModelsAction),
      matching: find.byType(ToggleTile),
    );
    expect(find.text(l10n.chatCompareNeedsMessage), findsOneWidget);
    expect(tester.widget<ToggleTile>(row).enabled, isFalse);
    expect(
      find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
      findsOneWidget,
    );

    // Typing a message makes it available.
    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    await tester.enterText(find.byType(TextField), draft);
    await settle(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    expect(tester.widget<ToggleTile>(row).enabled, isTrue);
    expect(find.text(l10n.chatCompareModelsDescription), findsOneWidget);
  });

  composerTest('Send on a draft that starts with saved models sends to both '
      'through the comparison host', (tester) async {
    final refusal = Completer<ChatSendPlaceholderHandle?>();
    await pump(
      tester,
      host: () => refusal.future,
      savedComparison: const [alpha, beta],
    );
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    await settle(tester);
    expect(sends.single.text, draft);
    expect(sends.single.models, ['alpha', 'beta']);
    expect(ordinarySends, isEmpty);
    expect(composerText(tester), isEmpty);

    refusal.complete(null);
    await settle(tester);
    expect(composerText(tester), draft);
  });

  composerTest('a screen that cannot admit a comparison sends the draft the '
      'ordinary way', (tester) async {
    await pump(
      tester,
      hostsComparison: false,
      savedComparison: const [alpha, beta],
    );
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();

    expect(ordinarySends, [draft]);
    expect(sends, isEmpty);
  });

  composerTest('a refused comparison brings its words back', (tester) async {
    final refusal = Completer<ChatSendPlaceholderHandle?>();
    await pump(tester, host: () => refusal.future);
    await tester.enterText(find.byType(TextField), draft);
    await compare(tester);

    expect(sends.single.text, draft);
    expect(sends.single.models, ['alpha', 'beta']);
    expect(composerText(tester), isEmpty);

    refusal.complete(null);
    await settle(tester);
    expect(composerText(tester), draft);
  });

  test('a note on its way from one chat still shows in another\'s box', () {
    ChatContextAttachment note() => ChatContextAttachment(
      id: 'note-tides',
      type: ChatContextAttachmentType.note,
      displayName: 'Tides',
    );
    final container = ProviderContainer(
      overrides: [contextAttachmentsProvider.overrideWith(_Notes.new)],
    );
    addTearDown(container.dispose);
    final notes = container.read(contextAttachmentsProvider.notifier) as _Notes
      ..show([note()]);
    container.read(leavingBoxProvider.notifier).leaves(const []);
    expect(container.read(boxContextProvider), isEmpty);

    final theirs = note();
    notes.show([theirs]);
    expect(container.read(boxContextProvider), [same(theirs)]);
  });

  test('a server file on its way from one chat still shows in another\'s box',
      () {
    final container = ProviderContainer(
      overrides: [
        attachedFilesProvider.overrideWith(
          () => AttachedFilesNotifier(followsChats: false),
        ),
        contextAttachmentsProvider.overrideWith(_Notes.new),
      ],
    );
    addTearDown(container.dispose);
    FileUploadState file() => FileUploadState(
      file: File('remote://chart'),
      fileName: 'chart.txt',
      fileSize: 1,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: 'chart',
    );
    final files = container.read(attachedFilesProvider.notifier);
    final (sent, theirs) = (file(), file());
    files.addUploaded([sent]);
    final sentOver = container.read(leavingBoxProvider.notifier).leaves([sent]);
    expect(container.read(boxFilesProvider), isEmpty);

    files
      ..clearAll()
      ..addUploaded([theirs]);
    expect(container.read(boxFilesProvider), [same(theirs)]);

    // Sent too, it stays out of the box when the first send is over.
    final theirsOver = container.read(leavingBoxProvider.notifier).leaves([
      theirs,
    ]);
    sentOver();
    expect(container.read(boxFilesProvider), isEmpty);
    theirsOver();
    expect(container.read(boxFilesProvider), [same(theirs)]);
  });

  composerTest('a refusal in the frame of the press leaves the keyboard '
      'down', (tester) async {
    final container = await pump(tester, draftHost: (_, _, _) async => null);
    container.read(composerAutofocusEnabledProvider.notifier).set(true);
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();
    final focus = tester.widget<TextField>(find.byType(TextField)).focusNode!;
    expect(focus.hasFocus, isTrue);
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.idle();
    expect(composerText(tester), draft);
    await tester.pump();
    await tester.pump();
    expect(focus.hasFocus, isFalse);
  });

  for (final left in [true, false]) {
    composerTest('a message that can\'t be stored ${left ? 'after its chat '
              'was left goes back to the draft' : 'stands in its chat'}, and '
        'its recording is kept', (tester) async {
      late ProviderContainer container;
      container = await pump(
        tester,
        draftHost: (text, _, onPrepared) async {
          try {
            await durableSend(
              container,
              text,
              null,
              onAssistantPlaceholderCreated: onPrepared,
            );
          } catch (_) {
            // It stands in the chat, failed.
          }
          return null;
        },
      );
      await recording(tester, container, 'sent-recording');
      await tester.runAsync(
        () => db.customStatement(
          'CREATE TRIGGER full BEFORE INSERT ON messages '
          "BEGIN SELECT RAISE(ABORT, 'The disk is full.'); END",
        ),
      );
      final storing = Completer<void>();
      unawaited(
        container
            .read(chatLocksProvider)
            .runExclusive('chat-a', () => storing.future),
      );
      await tester.enterText(find.byType(TextField), 'Four tiles');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await settle(tester);
      if (left) {
        container
            .read(activeConversationProvider.notifier)
            .set(_stored('chat-b'));
        container.read(chatMessagesProvider.notifier).clearMessages();
        await settle(tester);
      }
      storing.complete();
      await settle(tester);

      expect(
        container.read(chatMessagesProvider).map((message) => message.content),
        left ? isNot(contains('Four tiles')) : contains('Four tiles'),
      );
      expect(
        await pumpDatabaseOperation(
          tester,
          () => db.composerRecordingsDao.readPcm('sent-recording'),
        ),
        [1, 0, 2, 0],
      );
      final stored = await pumpDatabaseOperation(
        tester,
        () => ComposerDraftStore(db).read('chat', 'chat-a'),
      );
      expect('Four tiles'.allMatches(stored ?? ''), hasLength(1));
      if (left) return;

      // Another message leaves it to the one that failed.
      await tester.runAsync(() => db.customStatement('DROP TRIGGER full'));
      await tester.enterText(find.byType(TextField), 'Five tiles');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await settle(tester);
      expect(
        await pumpDatabaseOperation(
          tester,
          () async => [
            for (final row in await db.messagesDao.getForChat('chat-a'))
              if (row.role == 'user') row.content,
          ],
        ),
        contains('Five tiles'),
      );
      expect(
        await pumpDatabaseOperation(
          tester,
          () => db.composerRecordingsDao.readPcm('sent-recording'),
        ),
        [1, 0, 2, 0],
      );
    });
  }

  // The box is empty at the press; what is not taken comes back.
  for (final (what, meanwhile, shown, kept) in [
    ('where it was written', null, draft, draft),
    ('above what was typed since', 'And when?', '$draft\n\nAnd when?', null),
    ('in the chat that was left', #otherChat, '', draft),
    ('in the draft, after another sign-in', #signIn, null, draft),
  ]) {
    composerTest('a message that is refused is $what', (tester) async {
      final refusal = Completer<ChatSendPlaceholderHandle?>();
      final container = await pump(
        tester,
        draftHost: (_, _, _) => refusal.future,
      );
      final file = FileUploadState(
        file: File('/tides/chart.txt'),
        fileName: 'chart.txt',
        fileSize: 1,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: 'chart',
      );
      container.read(attachedFilesProvider.notifier).addUploaded([file]);
      await tester.enterText(find.byType(TextField), draft);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      // In the frame of the press, before anything is waited for.
      await tester.pump();
      expect(composerText(tester), isEmpty);
      expect(container.read(boxFilesProvider), isEmpty);

      switch (meanwhile) {
        case final String typed:
          await tester.enterText(find.byType(TextField), typed);
        case #otherChat:
          container
              .read(activeConversationProvider.notifier)
              .set(_stored('chat-b'));
        case #signIn:
          signIn.rotate();
      }
      await settle(tester);
      refusal.complete(null);
      await settle(tester);

      if (shown != null) expect(composerText(tester), shown);
      if (meanwhile != #otherChat) {
        expect(container.read(boxFilesProvider), [file]);
      }
      final stored = await pumpDatabaseOperation(
        tester,
        () => ComposerDraftStore(db).read('chat', 'chat-a'),
      );
      expect(stored, contains(kept ?? 'And when?'));
      if (meanwhile == #otherChat) {
        container
            .read(activeConversationProvider.notifier)
            .set(_stored('chat-a'));
        await settle(tester);
        expect(composerText(tester), draft);
        expect(container.read(boxFilesProvider), [file]);
      }
    });
  }

  composerTest('a chat opened while the setup sheet is showing is not sent '
      'the turn composed in the one before', (tester) async {
    final container = await pump(tester);
    await tester.enterText(find.byType(TextField), draft);
    await tester.tap(
      find.byKey(const ValueKey<String>('composer-overflow-button')),
    );
    await settle(tester);
    await tester.tap(find.text(l10n.chatCompareModelsAction));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey<String>('comparison-slot-1')));
    await settle(tester);
    await tester.tap(find.text('Beta'));
    await settle(tester);

    container.read(activeConversationProvider.notifier).set(_stored('chat-b'));
    await tester.tap(
      find.widgetWithText(ElevatedButton, l10n.chatCompareStart),
    );
    await settle(tester);

    expect(sends, isEmpty);
    expect(composerText(tester), isEmpty);
    container.read(activeConversationProvider.notifier).set(_stored('chat-a'));
    await settle(tester);
    expect(composerText(tester), draft);
  });

  composerTest('a committed turn clears the draft', (tester) async {
    await pump(tester);
    await compareWhileCommitting(tester);

    await finishCommit(tester);

    expect(composerText(tester), isEmpty);
  });

  composerTest('a committed new chat clears the draft', (tester) async {
    final container = await pump(tester, chatId: null);
    await compareWhileCommitting(tester);

    // The chat did not exist when the command started; the turn made it.
    expect(
      container.read(activeConversationProvider)?.id,
      startsWith('local:'),
    );
    await finishCommit(tester);

    expect(composerText(tester), isEmpty);
  });

  composerTest('a new chat the server has since given its own id still counts '
      'as the chat the turn is in', (tester) async {
    engine.remapActiveChatTo = 'server-chat';
    final container = await pump(tester, chatId: null);
    await compareWhileCommitting(tester);

    await finishCommit(tester);

    expect(container.read(activeConversationProvider)?.id, 'server-chat');
    expect(composerText(tester), isEmpty);
  });

  composerTest('a new chat whose draft moved to its server id with it shows '
      'no sent text', (tester) async {
    final container = await pump(tester, chatId: null);
    await compareWhileCommitting(tester);
    final localId = container.read(activeConversationProvider)!.id;

    // As the sync does it: the rows first, then the open chat.
    await pumpDatabaseOperation(
      tester,
      () => IdRemapper(db).remapChat(
        localId: localId,
        serverId: 'server-chat',
        serverCreatedAt: 1,
        serverUpdatedAt: 1,
      ),
    );
    container
        .read(activeConversationProvider.notifier)
        .remapIdInPlace(fromId: localId, toId: 'server-chat');
    await settle(tester);
    await finishCommit(tester);

    expect(composerText(tester), isEmpty);
  });

  composerTest('text typed while the turn is admitted is a newer draft and '
      'survives the commit', (tester) async {
    await pump(tester);
    await compareWhileCommitting(tester);

    await tester.enterText(find.byType(TextField), 'something else entirely');
    await finishCommit(tester);

    expect(composerText(tester), 'something else entirely');
  });

  composerTest('a draft edited and then typed back to the sent text is still '
      'a newer draft', (tester) async {
    await pump(tester);
    await compareWhileCommitting(tester);

    await tester.enterText(find.byType(TextField), 'a newer draft');
    await tester.enterText(find.byType(TextField), draft);
    await finishCommit(tester);

    expect(composerText(tester), draft);
  });

  composerTest('a result that arrives after the account changed never clears '
      'the new account\'s composer', (tester) async {
    await pump(tester);
    await compareWhileCommitting(tester);

    signIn.rotate();
    await tester.pump();
    await tester.enterText(find.byType(TextField), draft);
    await finishCommit(tester);

    expect(composerText(tester), draft);
  });

  composerTest('a result that arrives after another chat opened with the same '
      'text never clears that chat\'s composer', (tester) async {
    final container = await pump(tester);
    await compareWhileCommitting(tester);

    container.read(activeConversationProvider.notifier).set(_stored('chat-b'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), draft);
    await finishCommit(tester);

    // A separately edited input belongs to chat B, even with identical text.
    expect(composerText(tester), draft);
  });

  composerTest('a new chat the user left before the turn finished does not '
      'clear the chat they moved to', (tester) async {
    final container = await pump(tester, chatId: null);
    await compareWhileCommitting(tester);

    container.read(activeConversationProvider.notifier).set(_stored('chat-b'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), draft);
    await finishCommit(tester);

    expect(composerText(tester), draft);
  });
}

Conversation _stored(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: id,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);

Future<void> _seedChat(AppDatabase db, String id) => db
    .into(db.chats)
    .insert(
      ChatsCompanion.insert(
        id: id,
        title: id,
        createdAt: 1,
        updatedAt: 1,
        bodySynced: const Value(true),
      ),
    );

ApiService _api() => _QuietApi(
  serverConfig: const ServerConfig(
    id: 'compare-composer',
    name: 'compare-composer',
    url: 'https://compare.example.test',
  ),
  workerManager: WorkerManager(),
);

/// Answers the settings read an admission makes, without a network.
final class _QuietApi extends ApiService {
  _QuietApi({required super.serverConfig, required super.workerManager});

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}

/// The server drain that follows a commit. It sends nothing; it can be held,
/// which keeps the turn committed and the host's answer pending, and it can
/// remap the new chat to a server id the way the real drain does once the
/// server has created the chat.
final class _DrainEngine extends SyncEngine {
  Completer<void>? _gate;
  final Completer<void> _reached = Completer<void>();
  String? remapActiveChatTo;

  Future<void> get reachedDrain => _reached.future;

  void hold() => _gate = Completer<void>();

  void release() => _gate?.complete();

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    final remapTo = remapActiveChatTo;
    final active = ref.read(activeConversationProvider);
    if (remapTo != null && active != null && active.id.startsWith('local:')) {
      ref
          .read(activeConversationProvider.notifier)
          .remapIdInPlace(fromId: active.id, toId: remapTo);
    }
    if (!_reached.isCompleted) _reached.complete();
    await _gate?.future;
  }
}

/// Recordings whose look-up waits for [answer].
final class _HeldLookUp extends ComposerRecordingStore {
  _HeldLookUp(super.database);

  final answer = Completer<void>();

  @override
  Future<List<String>> savedIds(
    String scope,
    String chatId, {
    DateTime? after,
  }) async {
    await answer.future;
    return super.savedIds(scope, chatId, after: after);
  }
}

final class _DraftsWith extends ComposerDraftStore {
  _DraftsWith(super.database, this.recordings);

  @override
  final ComposerRecordingStore recordings;
}

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model build() => model;
}

final class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

final class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const <ChatMessage>[];
}

final class _NotTemporary extends TemporaryChatEnabled {
  @override
  bool build() => false;
}

final class _WebSearchOff extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _ImageGenerationOff extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _Models extends Models {
  _Models(this.listed);

  final List<Model> listed;

  @override
  Future<List<Model>> build() async => listed;
}

final class _AdvancedSettings extends AppSettingsNotifier {
  @override
  AppSettings build() =>
      const AppSettings(sendOnEnter: true, advancedFeaturesEnabled: true);
}

final class _Personalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

final class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

/// A new sign-in session: another account, or the same one signing back in.
final class _SignInEpoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();
}

final _signInEpoch = NotifierProvider<_SignInEpoch, Object>(_SignInEpoch.new);

final class _Streaming extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

class _Notes extends ContextAttachmentsNotifier {
  @override
  List<ChatContextAttachment> build() => const [];

  void show(List<ChatContextAttachment> notes) => state = notes;
}
