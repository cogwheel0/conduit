import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'dart:typed_data';
import 'package:drift/native.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import '../../../support/native_database.dart';

import 'package:conduit/features/chat/services/native_stt_service.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/views/native_chat_page_link.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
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
import 'package:conduit_core/testing/fake_user_settings_server.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Dictation transcribes into the draft; sending is a separate action.
void main() {
  const model = Model(id: 'alpha', name: 'Alpha');

  late List<String> sends;
  late _Queue queue;
  late _DictatingVoiceInput voice;
  late ProviderContainer container;

  Future<void> pump(
    WidgetTester tester, {
    ComposerDraftContext? draftOwner,
    NativeChatPageLink? nativePage,
    bool notesOn = false,
    VoiceInputService? service,
    Map<String, dynamic>? chatPermissions,
    bool autoSend = false,
    ApiService? account,
    Future<bool> Function(String text)? onPostDraft,
  }) async {
    sends = [];
    voice = _DictatingVoiceInput();
    container = ProviderContainer(
      overrides: [
        if (draftOwner != null) ...[
          _draftOwner.overrideWith(() => _DraftOwner(draftOwner)),
          composerDraftContextProvider.overrideWith(
            (ref) => ref.watch(_draftOwner),
          ),
        ],
        if (notesOn) notesFeatureEnabledProvider.overrideWith(_NotesOn.new),
        voiceInputServiceProvider.overrideWithValue(service ?? voice),
        if (account != null) ...[
          apiServiceProvider.overrideWithValue(account),
          composerBusyFactsProvider.overrideWithValue(_idle),
        ] else ...[
          dictationAutoSendProvider.overrideWith(() => _AutoSend(autoSend)),
          composerBusyFactsProvider.overrideWith((ref) => ref.watch(_busy)),
          chatDraftQueueProvider.overrideWith(() => queue = _Queue()),
        ],
        if (chatPermissions == null)
          voiceInputAvailableProvider.overrideWith((ref) async => true)
        else
          userPermissionsProvider.overrideWith(
            (ref) async => {'chat': chatPermissions},
          ),
        selectedModelProvider.overrideWith(() => _Selected(model)),
        activeConversationProvider.overrideWith(() => _Active('chat-a')),
        modelsProvider.overrideWith(() => _Models(const [model])),
        chatMessagesProvider.overrideWith(_Messages.new),
        reviewerModeProvider.overrideWithValue(false),
        isOnlineProvider.overrideWithValue(true),
        temporaryChatEnabledProvider.overrideWith(_NotTemporary.new),
        webSearchEnabledProvider.overrideWith(_WebSearchOff.new),
        imageGenerationEnabledProvider.overrideWith(_ImageGenerationOff.new),
        authTokenProvider3.overrideWithValue('token'),
        isAuthenticatedProvider2.overrideWithValue(true),
        appSettingsProvider.overrideWith(_Settings.new),
        isChatStreamingProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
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
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: sends.add,
              onPostDraft: onPostDraft,
              onVoiceCall: chatPermissions == null ? null : () {},
              // As the chat page names it, so text given back reaches it.
              composerTextInsertionTargetId: chatComposerTextInsertionTargetId,
              nativePage: nativePage,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  String composerText(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  Future<void> startDictation(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pumpAndSettle();
    expect(voice.listening, isTrue);
  }

  const callButton = ValueKey('primary-btn-voice-call');
  for (final (permissions, microphone, call) in [
    (const {'stt': false, 'call': true}, false, true),
    (const {'stt': true, 'call': false}, true, false),
    (const {'stt': true, 'call': true}, true, true),
  ]) {
    testWidgets('an account with $permissions', (tester) async {
      await pump(tester, chatPermissions: permissions);
      expect(find.byIcon(Icons.mic).evaluate().isNotEmpty, microphone);
      expect(find.byKey(callButton).evaluate().isNotEmpty, call);
    });
  }

  // A message given back to the composer (a send Hermes did not take) went
  // in at the caret, into whatever the user had begun since.
  testWidgets('a message given back goes only into an empty composer, which '
      'says whether it holds text', (tester) async {
    await pump(tester);
    final insertions = container.read(composerTextInsertionProvider.notifier);
    void giveBack(String text) => insertions.insert(
      targetId: chatComposerTextInsertionTargetId,
      text: text,
      onlyIntoEmpty: true,
    );
    bool holdsText() => insertions.holdsText(chatComposerTextInsertionTargetId);

    expect(holdsText(), isFalse);
    await tester.enterText(find.byType(TextField), 'A newer draft');
    expect(holdsText(), isTrue);
    giveBack('The kept message');
    await tester.pumpAndSettle();
    expect(composerText(tester), 'A newer draft');

    await tester.enterText(find.byType(TextField), '');
    giveBack('The kept message');
    await tester.pumpAndSettle();
    expect(composerText(tester), 'The kept message');

    await tester.pumpWidget(const SizedBox());
    expect(holdsText(), isFalse);
  });

  testWidgets('dictation preserves typed text and requires an explicit send', (
    tester,
  ) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField), 'A small garden.');
    await startDictation(tester);
    expect(find.byKey(const ValueKey('primary-btn-send')), findsNothing);

    voice.transcriptOnStop = 'Add a blue pot.';
    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pumpAndSettle();

    expect(voice.stopCalls, 1);
    expect(sends, isEmpty);
    expect(composerText(tester), 'A small garden. Add a blue pot.');
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pumpAndSettle();
    expect(sends, ['A small garden. Add a blue pot.']);
  });

  for (final byStop in [true, false]) {
    testWidgets('with Auto-Send, a dictation ended ${byStop ? 'by Stop' : 'by '
        'itself'} is sent with what was typed', (tester) async {
      await pump(tester, autoSend: true);
      await tester.enterText(find.byType(TextField), 'A small garden.');
      await startDictation(tester);
      if (byStop) {
        voice.transcriptOnStop = 'Add a blue pot.';
        await tester.tap(
          find.byKey(const ValueKey('composer-dictation-stop-button')),
        );
      } else {
        voice
          ..say('Add a blue pot.')
          ..end();
      }
      await tester.pumpAndSettle();
      expect(sends, ['A small garden. Add a blue pot.']);
      expect(composerText(tester), isEmpty);
    });
  }

  testWidgets('with Auto-Send, words wait in the box after an error, when they '
      'are not complete, for another chat or model, in a channel, under the '
      'native page, and with nothing said', (tester) async {
    final posts = <String>[];
    for (final (what, act, kept) in <(String, void Function(), String)>[
      ('nothing said', () => voice.end(), ''),
      ('an error', () => voice.fail(StateError('noise')), 'Blue pots'),
      ('not complete', () => voice.end(complete: false), 'Blue pots'),
      (
        'another model',
        () {
          container
              .read(selectedModelProvider.notifier)
              .set(const Model(id: 'beta', name: 'Beta'));
          voice.end();
        },
        'Blue pots',
      ),
      ('a channel', () => voice.end(), 'Blue pots'),
      ('the native page', () => voice.end(), 'Blue pots'),
    ]) {
      final page = what == 'the native page' ? _CoveringPage() : null;
      await pump(
        tester,
        autoSend: true,
        nativePage: page,
        onPostDraft: what == 'a channel'
            ? (text) async {
                posts.add(text);
                return true;
              }
            : null,
      );
      await startDictation(tester);
      if (kept.isNotEmpty) voice.say(kept);
      await tester.pump();
      act();
      await tester.pumpAndSettle();
      expect(sends, isEmpty, reason: what);
      expect(posts, isEmpty, reason: what);
      expect(composerText(tester), kept, reason: what);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }

    await pump(tester, autoSend: true);
    await startDictation(tester);
    voice
      ..transcriptOnStop = 'Blue pots'
      ..stopGate = Completer<void>();
    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pump();
    container.read(activeConversationProvider.notifier).set(_stored('chat-b'));
    voice.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
  });

  testWidgets('with Auto-Send, a message whose file is still uploading waits in '
      'the box, also while an answer runs', (tester) async {
    for (final busy in [_idle, _answering]) {
      await pump(tester, autoSend: true);
      container.read(_busy.notifier).become(busy);
      await startDictation(tester);
      container.read(attachedFilesProvider.notifier).state = [
        FileUploadState(
          file: File('/synthetic/tray/reeds.png'),
          fileName: 'reeds.png',
          fileSize: 3,
          progress: 0.5,
          status: FileUploadStatus.uploading,
        ),
      ];
      voice
        ..say('Blue pots')
        ..end();
      // Its spinner never settles.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(sends, isEmpty);
      expect(composerText(tester), 'Blue pots');
      expect(container.read(attachedFilesProvider), hasLength(1));
      container.read(chatDraftQueueProvider);
      expect(queue.queued, isEmpty);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('with Auto-Send, words wait in the box while the expanded editor '
      'is open, which does not show them', (tester) async {
    await pump(tester, autoSend: true);
    await tester.enterText(
      find.byType(TextField),
      [for (var i = 0; i < 12; i++) 'Row $i of the bed'].join('\n'),
    );
    await startDictation(tester);
    final typed = composerText(tester);
    await tester.tap(find.byIcon(Icons.open_in_full));
    await tester.pumpAndSettle();
    voice
      ..say('Add a blue pot.')
      ..end();
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    expect(typed, isNotEmpty);
  });

  testWidgets('each dictation asks the account for Auto-Send anew', (
    tester,
  ) async {
    final server = FakeUserSettingsServer({
      'ui': {'speechAutoSend': true},
    });
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    await pump(
      tester,
      account: ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://chat.example',
        ),
        workerManager: workers,
        authToken: 'token',
      )..dio.httpClientAdapter = server,
    );
    Future<void> dictate(String words) async {
      await startDictation(tester);
      await tester.runAsync(pumpEventQueue);
      await tester.pump();
      voice
        ..say(words)
        ..end();
      await tester.pumpAndSettle();
    }

    await dictate('Blue pots');
    expect(sends, ['Blue pots']);
    // Switched off on the web meanwhile.
    server.settings = {
      'ui': {'speechAutoSend': false},
    };
    await tester.enterText(find.byType(TextField), '');
    await dictate('Red pots');
    expect(sends, ['Blue pots']);
    expect(composerText(tester), 'Red pots');
  });

  testWidgets('stop while recording keeps what was said', (tester) async {
    await pump(tester);
    await startDictation(tester);

    voice.transcriptOnStop = 'book the table for eight';
    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pumpAndSettle();

    expect(voice.stopCalls, 1);
    expect(composerText(tester), 'book the table for eight');
    expect(sends, isEmpty);
  });

  testWidgets('Enter stops dictation and keeps the combined text unsent', (
    tester,
  ) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField), 'Four tiles');
    await startDictation(tester);
    voice.transcriptOnStop = 'and one blue tile';
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(voice.stopCalls, 1);
    expect(sends, isEmpty);
    expect(composerText(tester), 'Four tiles and one blue tile');
  });

  testWidgets('a late transcript stays in the chat that started it', (
    tester,
  ) async {
    await pump(tester);
    await startDictation(tester);

    voice
      ..transcriptOnStop = 'book the table for eight'
      ..stopGate = Completer<void>();
    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pump();
    // The user opens another chat while the server transcribes.
    container.read(activeConversationProvider.notifier).set(_stored('chat-b'));
    voice.stopGate!.complete();
    await tester.pumpAndSettle();

    expect(sends, isEmpty);
    expect(composerText(tester), isEmpty);
    container.read(activeConversationProvider.notifier).set(_stored('chat-a'));
    await tester.pumpAndSettle();
    expect(composerText(tester), 'book the table for eight');
  });

  testWidgets(
    'dictation stays with its starting chat after another chat opens while '
    'recording',
    (tester) async {
      await pump(tester);
      await startDictation(tester);

      voice.transcriptOnStop = 'book the table for eight';
      // Switching chats stops capture; the final words stay with its owner.
      container
          .read(activeConversationProvider.notifier)
          .set(_stored('chat-b'));
      await tester.pumpAndSettle();
      expect(voice.stopCalls, 1);
      expect(sends, isEmpty);
      expect(composerText(tester), isEmpty);
      container
          .read(activeConversationProvider.notifier)
          .set(_stored('chat-a'));
      await tester.pumpAndSettle();
      expect(composerText(tester), 'book the table for eight');
    },
  );

  testWidgets('unmounting waits for the final audio before closing its writer', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
      scope: 'new:', chatId: '', store: store, temporary: false,
    );
    try {
      await pump(tester, draftOwner: owner);
      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
      voice.recording!.add(Uint8List.fromList([1, 2]));
      voice.tailOnStop = Uint8List.fromList([3, 4]);
      voice.stopGate = Completer<void>();
      await tester.pumpWidget(const SizedBox.shrink());
      voice.stopGate!.complete();
      await pumpDatabaseOperation(tester, () => voice.stopped.future);
      final saved = await pumpDatabaseOperation(tester, () => store.recordings.watch('new:', '').firstWhere((rows) => rows.any((row) => row.byteCount > 0)));
      expect(saved, hasLength(1));
      final pcm = await pumpDatabaseOperation(tester, () => store.recordings.readPcm(saved.single.id));
      expect(pcm, [1, 2, 3, 4]);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets('a recording that could not be saved is offered for Retry again '
      'at the next dictation, which waits for it', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
      scope: 'new:', chatId: '', store: store, temporary: false,
    );
    try {
      await pump(tester, draftOwner: owner);
      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
      await tester.pumpAndSettle();
      await pumpDatabaseOperation(tester, () => db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_recording_chunks '
        "BEGIN SELECT RAISE(ABORT, 'full'); END",
      ));
      voice.recording!.add(Uint8List.fromList([1, 2]));
      await tester.tap(find.byKey(const ValueKey('composer-dictation-stop-button')));
      await pumpDatabaseOperation(tester, () => voice.stopped.future);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Retry'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('Retry'), findsNothing);

      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => db.customSelect('SELECT 1').get());
      await tester.pump(const Duration(milliseconds: 500));
      expect(voice.initializeCalls, 1);
      await pumpDatabaseOperation(tester, () => db.customStatement('DROP TRIGGER full'));
      await tester.tap(find.text('Retry'));
      final saved = await pumpDatabaseOperation(tester, () => store.recordings.watch('new:', '').firstWhere((rows) => rows.any((row) => row.byteCount > 0)));
      expect(saved, hasLength(1));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets('an empty recording that could not be removed is not offered for '
      'Retry at the next dictation', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
      scope: 'new:', chatId: '', store: store, temporary: false,
    );
    try {
      await pump(tester, draftOwner: owner);
      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
      await tester.pumpAndSettle();
      await pumpDatabaseOperation(tester, () => db.customStatement(
        'CREATE TRIGGER kept BEFORE DELETE ON composer_recordings '
        "BEGIN SELECT RAISE(ABORT, 'kept'); END",
      ));
      await tester.tap(find.byKey(const ValueKey('composer-dictation-stop-button')));
      await pumpDatabaseOperation(tester, () => voice.stopped.future);
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => db.customSelect('SELECT 1').get());
      await tester.pump(const Duration(milliseconds: 500));
      expect(voice.initializeCalls, 1);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets('the native page empties the box for a send, and the draft under '
      'a shared text does not come up before the answer', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (
        backend: 'example',
        account: 'paper',
        principal: 'reader',
        session: null,
      ),
      scope: 'new:',
      chatId: '',
      store: store,
      temporary: false,
    );
    final link = NativeChatPageLink(
      page: NativeChatPage(api: _PageApi()),
      onCoveredChanged: () {},
      handOffs: (_) => _noHandOffs,
    );
    addTearDown(link.dispose);
    try {
      await pump(tester, draftOwner: owner, nativePage: link);
      await tester.enterText(find.byType(TextField), 'My draft');
      await tester.pumpAndSettle();
      container.read(prefilledInputTextProvider.notifier).set('Shared');
      await tester.pumpAndSettle();
      expect(composerText(tester), 'Shared');

      expect(link.composer!.applyDraft(null, ''), isTrue);
      await tester.pumpAndSettle();
      expect(composerText(tester), isEmpty);
      final kept = await pumpDatabaseOperation(
        tester,
        () => store.read('new:', ''),
      );
      expect(kept, contains('My draft'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets(
    'a Cancel while a dictated draft is still saving puts the draft back as '
    'it was and keeps nothing said',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final store = _HeldDraftStore(db);
      final ComposerDraftContext owner = (
        owner: (
          backend: 'example',
          account: 'paper',
          principal: 'reader',
          session: null,
        ),
        scope: 'new:',
        chatId: '',
        store: store,
        temporary: false,
      );
      final link = NativeChatPageLink(
        page: NativeChatPage(api: _PageApi()),
        onCoveredChanged: () {},
        handOffs: (_) => _noHandOffs,
      );
      addTearDown(link.dispose);
      try {
        await pump(tester, draftOwner: owner, nativePage: link);
        await tester.enterText(find.byType(TextField), 'A small garden.');
        await tester.pumpAndSettle();
        link.composer!.startDictation();
        await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
        await tester.pumpAndSettle();
        expect(voice.listening, isTrue);

        // A partial result reaches the field; its save is held open.
        store.gate = Completer<void>();
        voice.say('book the table');
        await tester.pump();
        expect(composerText(tester), 'A small garden. book the table');

        final cancelled = link.composer!.cancelDictation();
        await tester.pump();
        expect(
          voice.cancelCalls,
          1,
          reason: 'capture stops at once, before the save it waits for',
        );
        store.gate!.complete();
        await pumpDatabaseOperation(tester, () => cancelled);
        await tester.pumpAndSettle();
        // A result after Cancel is not taken either.
        voice.say('for eight');
        await tester.pumpAndSettle();

        expect(composerText(tester), 'A small garden.');
        final recordings = await pumpDatabaseOperation(
          tester,
          () => store.recordings.watch('new:', '').first,
        );
        expect(recordings, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await pumpDatabaseOperation(tester, db.close);
      }
    },
  );

  testWidgets(
    "a Cancel while the next dictation starts keeps the last one's recording",
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final store = _HeldRecordingStore(db);
      final ComposerDraftContext owner = (
        owner: (
          backend: 'example',
          account: 'paper',
          principal: 'reader',
          session: null,
        ),
        scope: 'new:',
        chatId: '',
        store: store,
        temporary: false,
      );
      final link = NativeChatPageLink(
        page: NativeChatPage(api: _PageApi()),
        onCoveredChanged: () {},
        handOffs: (_) => _noHandOffs,
      );
      addTearDown(link.dispose);
      try {
        await pump(tester, draftOwner: owner, nativePage: link);
        link.composer!.startDictation();
        await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
        voice.recording!.add(Uint8List.fromList([1, 2]));
        link.composer!.stopDictation();
        await pumpDatabaseOperation(tester, () => voice.stopped.future);
        final kept = await pumpDatabaseOperation(
          tester,
          () => store.recordings
              .watch('new:', '')
              .firstWhere((rows) => rows.any((row) => row.byteCount > 0)),
        );

        await tester.pumpAndSettle();
        expect(voice.initializeCalls, 1);

        // The next dictation is cancelled before its recording has begun.
        store.held.gate = Completer<void>();
        link.composer!.startDictation();
        await tester.pump();
        expect(voice.initializeCalls, 2, reason: 'the second run is starting');
        await pumpDatabaseOperation(
          tester,
          () => link.composer!.cancelDictation(),
        );
        store.held.gate!.complete();
        await tester.pumpAndSettle();

        final left = await pumpDatabaseOperation(
          tester,
          () => store.recordings.watch('new:', '').first,
        );
        expect(
          left.map((row) => row.id),
          contains(kept.single.id),
          reason: 'only the cancelled run\'s recording may go',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await pumpDatabaseOperation(tester, db.close);
      }
    },
  );

  testWidgets(
    "the native page's panel follows the draft's words and dictation: Save "
    'as Note once words are typed and nothing records, listed again only '
    'when that changes',
    (tester) async {
      final page = _ListingPage();
      final link = NativeChatPageLink(
        page: page,
        onCoveredChanged: () {},
        handOffs: (_) => _noHandOffs,
      );
      addTearDown(link.dispose);
      await pump(tester, nativePage: link, notesOn: true);
      page.listed.clear();

      await tester.enterText(find.byType(TextField), 'A');
      await tester.enterText(find.byType(TextField), 'Ab');
      await tester.enterText(find.byType(TextField), 'Abc');
      await tester.pump();
      expect(page.listed, hasLength(1), reason: 'not every keystroke');
      expect(page.listed.last, contains('saveDraftAsNote'));

      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(page.listed, hasLength(2));
      expect(page.listed.last, isNot(contains('saveDraftAsNote')));

      // Dictated words while recording: no Save as Note yet.
      link.composer!.startDictation();
      await tester.pumpAndSettle();
      voice.say('book the table');
      await tester.pumpAndSettle();
      expect(composerText(tester), 'book the table');
      expect(page.listed.last, isNot(contains('saveDraftAsNote')));

      // Done with the same words: it is offered now.
      link.composer!.stopDictation();
      await tester.pumpAndSettle();
      expect(composerText(tester), 'book the table');
      expect(page.listed.last, contains('saveDraftAsNote'));
    },
  );

  testWidgets('stopping with nothing said sends nothing', (tester) async {
    await pump(tester);
    await startDictation(tester);

    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pumpAndSettle();

    expect(voice.stopCalls, 1);
    expect(sends, isEmpty);
  });

  testWidgets('dictation refused in Settings says which permission, with '
      'Open Settings, which opens them', (tester) async {
    await pump(tester);
    voice
      ..refused = VoiceInputRefusal.speechRecognition
      ..beginError = Exception('Speech recognition permission was not granted');
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pumpAndSettle();

    expect(find.text('Speech recognition permission denied'), findsOneWidget);
    await tester.tap(find.text('Open Settings'));
    await tester.pumpAndSettle();
    expect(voice.settingsOpened, 1);
  });

  testWidgets('the iPhone\'s recognizer refused as it starts says so, with '
      'Open Settings', (tester) async {
    final service = _RefusedRecognizerInput();
    addTearDown(service.dispose);
    await pump(tester, service: service);
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pumpAndSettle();

    expect(find.text('Speech recognition permission denied'), findsOneWidget);
    expect(find.text('Open Settings'), findsOneWidget);
    expect(find.byIcon(Icons.mic), findsOneWidget);
  });

  test('a call whose recognizer is refused as it starts fails with that',
      () async {
    final service = _RefusedRecognizerInput();
    addTearDown(service.dispose);
    await expectLater(
      service.beginListeningEvents(),
      throwsA(isA<VoiceInputSpeechRefusedException>()),
    );
  });

  testWidgets('with nothing to recognize speech, dictation says it is not '
      'available', (tester) async {
    final service = _RefusedRecognizerInput(missing: true);
    addTearDown(service.dispose);
    await pump(tester, service: service);
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pumpAndSettle();

    expect(find.text('Voice input is not available'), findsOneWidget);
    expect(find.byIcon(Icons.mic), findsOneWidget);
  });

  for (final (code, server, said) in const [
    (
      'ANDROID_SPEECH_5',
      true,
      "On-device speech recognition isn't working on this device. Switch "
          'Speech to Text to Server in Settings → Voice.',
    ),
    (
      'ANDROID_SPEECH_5',
      false,
      "On-device speech recognition isn't working on this device.",
    ),
    (
      'ANDROID_SPEECH_POWER_SAVE',
      true,
      'Power saving mode may be blocking on-device speech recognition. Turn '
          'off Power saving or switch Speech to text to Server.',
    ),
    (
      'ANDROID_SPEECH_POWER_SAVE',
      false,
      'Power saving mode may be blocking on-device speech recognition. Turn '
          'off Power saving.',
    ),
  ]) {
    testWidgets('dictation whose recognizer fails with $code says why, '
        '${server ? 'also' : 'without a server too,'} when some audio was kept', (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final store = ComposerDraftStore(db);
      final ComposerDraftContext owner = (
        owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
        scope: 'new:', chatId: '', store: store, temporary: false,
      );
      final service = _FailingRecognizerInput(code, server: server);
      try {
        await pump(tester, draftOwner: owner, service: service);
        await tester.tap(find.byIcon(Icons.mic));
        await pumpDatabaseOperation(tester, () => service.started);
        await tester.pumpAndSettle();
        service.fail();
        final kept = await pumpDatabaseOperation(tester, () => store.recordings.watch('new:', '').firstWhere((rows) => rows.any((row) => row.byteCount > 0)));
        expect(kept, hasLength(1));
        await pumpDatabaseOperation(tester, () => service.stopped);
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text(said), findsOneWidget);
        // Long enough to read.
        await tester.pump(const Duration(seconds: 4));
        expect(find.text(said), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpDatabaseOperation(tester, service.dispose);
        container.dispose();
        await pumpDatabaseOperation(tester, db.close);
      }
    });
  }

  // The failure belongs to the chat dictated in, and so does its advice.
  for (final whileAsking in [false, true]) {
    testWidgets('dictation that fails says nothing in the chat switched to '
        'while ${whileAsking ? 'the permissions are read' : 'its recording closes'}', (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final store = ComposerDraftStore(db);
      ComposerDraftContext chat(String id) => (
        owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
        scope: 'chat:$id', chatId: id, store: store, temporary: false,
      );
      final service = _FailingRecognizerInput('ANDROID_SPEECH_5', server: true);
      final asked = service.refusalGate = Completer<void>();
      if (!whileAsking) asked.complete();
      try {
        await pump(tester, draftOwner: chat('one'), service: service);
        await tester.tap(find.byIcon(Icons.mic));
        await pumpDatabaseOperation(tester, () => service.started);
        await tester.pumpAndSettle();
        service.fail();
        if (whileAsking) {
          await pumpDatabaseOperation(tester, () => service.refusalAsked.future);
        } else {
          await tester.pump();
          expect(service.refusalAsked.isCompleted, isFalse);
        }
        container.read(_draftOwner.notifier).show(chat('two'));
        if (whileAsking) asked.complete();
        await pumpDatabaseOperation(tester, () => service.stopped);
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.textContaining('On-device speech recognition'), findsNothing);
        expect(find.byIcon(Icons.mic), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpDatabaseOperation(tester, service.dispose);
        container.dispose();
        await pumpDatabaseOperation(tester, db.close);
      }
    });
  }

  testWidgets('dictation that fails says nothing once it is tried again in '
      'the same chat', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final service = _FailingRecognizerInput('ANDROID_SPEECH_5', server: true);
    final asked = service.refusalGate = Completer<void>();
    try {
      await pump(tester, draftOwner: (
        owner: (backend: 'example', account: 'paper', principal: 'reader', session: null),
        scope: 'chat:one', chatId: 'one', store: store, temporary: false,
      ), service: service);
      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => service.started);
      await tester.pumpAndSettle();
      service.fail();
      await pumpDatabaseOperation(tester, () => service.refusalAsked.future);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.mic));
      await pumpDatabaseOperation(tester, () => service.startedAgain);
      asked.complete();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.textContaining('On-device speech recognition'), findsNothing);
      expect(find.byIcon(Icons.mic), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpDatabaseOperation(tester, service.dispose);
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets('the microphone declined once says so, without Open Settings: '
      'the next press asks again', (tester) async {
    await pump(tester);
    voice
      ..refused = VoiceInputRefusal.microphoneThisTime
      ..beginError = Exception('Microphone permission not granted');
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pumpAndSettle();

    expect(find.text('Microphone permission denied'), findsOneWidget);
    expect(find.text('Open Settings'), findsNothing);
  });

  testWidgets('under the native page the refusal is the page\'s notice, and '
      'its Open Settings opens them', (tester) async {
    final page = NativeChatPage(api: _PageApi())..covering.value = true;
    final link = NativeChatPageLink(
      page: page,
      onCoveredChanged: () {},
      handOffs: (_) => _noHandOffs,
    );
    addTearDown(link.dispose);
    await pump(tester, nativePage: link);
    voice
      ..refused = VoiceInputRefusal.microphone
      ..beginError = Exception('Microphone permission not granted');
    link.composer!.startDictation();
    await tester.pumpAndSettle();

    expect(find.text('Microphone permission denied'), findsNothing);
    final pressed = await page.handOff(
      PlatformNativeChatPageHandOff(
        kind: PlatformNativeChatPageHandOffKind.composerNoticeAction,
        revision: 1,
      ),
    );
    expect(pressed, isTrue);
    expect(voice.settingsOpened, 1);
  });
}

/// The chat the composer holds, which a test can switch.
final _draftOwner = NotifierProvider<_DraftOwner, ComposerDraftContext>(
  () => throw UnimplementedError(),
);

class _DraftOwner extends Notifier<ComposerDraftContext> {
  _DraftOwner(this._first);

  final ComposerDraftContext _first;

  @override
  ComposerDraftContext build() => _first;

  void show(ComposerDraftContext next) => state = next;
}

class _TakesSpeech extends Fake implements ServerSpeechProvider {
  @override
  ServerSpeechSource get source => ServerSpeechSource.direct;

  @override
  bool get canTranscribe => true;
}

/// The app's own service, over an Android recognizer that takes some audio
/// and then fails with [code].
class _FailingRecognizerInput extends VoiceInputService {
  _FailingRecognizerInput(String code, {required bool server})
    : this._(code, _FailingRecognizer(), server);
  _FailingRecognizerInput._(this.code, this._recognizer, bool server)
    : super(
        nativeStt: _recognizer,
        serverSpeech: () => server ? _TakesSpeech() : null,
      );

  final String code;
  final _FailingRecognizer _recognizer;

  Future<void> get started => _recognizer.started.future;
  Future<void> get startedAgain => _recognizer.startedAgain.future;

  /// Holds the answer about permissions; [refusalAsked] says it was asked.
  Completer<void>? refusalGate;
  final refusalAsked = Completer<void>();

  /// Until the failed listen is over, its recording closed.
  Future<void> get stopped => textStream.drain<void>().catchError((Object _) {});

  void fail() => _recognizer.events
    ..add(NativeSttEvent(type: 'audio', pcm: Uint8List(640)))
    ..add(NativeSttEvent(type: 'error', code: code));

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.android;
  @override
  Future<bool> checkPermissions() async => true;
  @override
  Future<VoiceInputRefusal?> refusal() async {
    if (!refusalAsked.isCompleted) refusalAsked.complete();
    await refusalGate?.future;
    return null;
  }
}

class _FailingRecognizer extends _RefusedRecognizer {
  _FailingRecognizer() : super(missing: false);

  final events = StreamController<NativeSttEvent>.broadcast();
  final started = Completer<void>();
  final startedAgain = Completer<void>();

  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = false,
    bool emitAudio = false,
  }) async {
    (started.isCompleted ? startedAgain : started).complete();
    return events.stream;
  }
}

/// The app's own service, over a recognizer iOS refuses, or with none.
class _RefusedRecognizerInput extends VoiceInputService {
  _RefusedRecognizerInput({this.missing = false})
    : super(nativeStt: _RefusedRecognizer(missing: missing));

  final bool missing;

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.ios;
  @override
  Future<bool> checkPermissions() async => true;
  @override
  Future<VoiceInputRefusal?> refusal() async =>
      missing ? null : VoiceInputRefusal.speechRecognition;
}

class _RefusedRecognizer extends Fake implements NativeSttService {
  _RefusedRecognizer({required this.missing});

  final bool missing;

  @override
  bool get isSupportedPlatform => true;
  @override
  bool get audioRecoverySupported => true;
  @override
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback = false,
  }) async => NativeSttAvailability(available: !missing);
  @override
  Future<NativeSttLocales> getLocales({String? deviceLocaleId}) async =>
      const NativeSttLocales(locales: []);
  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = false,
    bool emitAudio = false,
  }) async =>
      throw const NativeSttException('Speech recognition permission was not granted');
  @override
  Future<void> stopListening() async {}
}

/// Server dictation: no text while recording; stopping hands the speech to
/// the server, and its transcript reaches the listener before the stop
/// returns, as [VoiceInputService.stopListening] does.
class _DictatingVoiceInput extends VoiceInputService {
  StreamController<String>? _run;

  /// Listening fails to start with this, the person having refused
  /// [refused] in Settings.
  Object? beginError;
  VoiceInputRefusal? refused;
  int settingsOpened = 0;

  @override
  Future<VoiceInputRefusal?> refusal() async => refused;

  @override
  Future<bool> openSystemSettings() async {
    settingsOpened++;
    return true;
  }

  String? transcriptOnStop;
  int stopCalls = 0;
  VoiceInputRecording? recording;
  Uint8List? tailOnStop;
  final recordingReady = Completer<void>();
  final stopped = Completer<void>();

  /// Holds the stop open, like a transcription still on its way.
  Completer<void>? stopGate;

  bool get listening => _run != null;

  /// A partial result while listening.
  void say(String text) => _run?.add(text);

  /// The listen ends by itself, after a pause.
  void end({bool complete = true}) {
    _complete = complete;
    unawaited(_run?.close());
    _run = null;
  }

  void fail(Object error) {
    _run?.addError(error);
    end();
  }

  bool _complete = true;

  @override
  bool get heardToTheEnd => _complete;

  int cancelCalls = 0;

  @override
  Future<void> cancelListening() async {
    cancelCalls++;
    final run = _run;
    _run = null;
    await run?.close();
  }

  @override
  bool get isSupportedPlatform => true;

  @override
  bool get recordingRecoverySupported => true;

  int initializeCalls = 0;

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async {
    initializeCalls++;
    return true;
  }

  @override
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    if (beginError case final error?) throw error;
    final run = StreamController<String>.broadcast();
    _run = run;
    this.recording = recording;
    if (!recordingReady.isCompleted) recordingReady.complete();
    return run.stream;
  }

  @override
  Future<void> stopListening() async {
    stopCalls++;
    final run = _run;
    _run = null;
    if (run == null) return;
    await stopGate?.future;
    if (tailOnStop case final tail?) recording?.add(tail);
    final transcript = transcriptOnStop;
    if (transcript != null) run.add(transcript);
    await run.close();
    if (!stopped.isCompleted) stopped.complete();
  }

  @override
  Future<void> dispose() async {}
}

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model build() => model;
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

final class _Active extends ActiveConversationNotifier {
  _Active(this.id);

  final String id;

  @override
  Conversation? build() => _stored(id);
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

final class _AutoSend extends DictationAutoSend {
  _AutoSend(this.on);

  final bool on;

  @override
  bool build() => on;
}

const ComposerBusyFacts _idle = (
  answering: false,
  stop: false,
  queue: false,
  hermes: ComposerBusyHermes.none,
);
const ComposerBusyFacts _answering = (
  answering: true,
  stop: true,
  queue: true,
  hermes: ComposerBusyHermes.none,
);

final _busy = NotifierProvider<_Busy, ComposerBusyFacts>(_Busy.new);

class _Busy extends Notifier<ComposerBusyFacts> {
  @override
  ComposerBusyFacts build() => _idle;

  void become(ComposerBusyFacts next) => state = next;
}

/// Takes what is queued, as while an answer runs.
class _Queue extends ChatDraftQueueController {
  final queued = <String>[];

  @override
  QueuedChatDraft? enqueue(String text) {
    queued.add(text);
    return null;
  }
}

class _CoveringPage extends Fake implements NativeChatPageLink {
  @override
  NativeComposerPort? composer;
  @override
  bool get covered => true;
  @override
  bool composerNotice(
    String message, {
    String? action,
    void Function()? onAction,
  }) => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(sendOnEnter: true);
}

final class _Personalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

final class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

/// Holds each draft save open while [gate] is pending.
final class _HeldDraftStore extends ComposerDraftStore {
  _HeldDraftStore(super.database);

  Completer<void>? gate;

  @override
  Future<void> save(String scope, String chatId, String content) async {
    await gate?.future;
    return super.save(scope, chatId, content);
  }
}

class _PageApi implements NativeChatPageHostApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

final _noHandOffs = NativeChatPageHandOffs(
  openSidebar: () {},
  dragSidebar: () => false,
  pickModel: () {},
  newChat: () {},
  openSettings: () {},
  openComputer: () {},
  resolveChat: (_) => null,
  openChat: (_) async {},
  applyDraft: (_, _) => false,
  openAttachments: () {},
  startDictation: () {},
  stopDictation: () {},
  cancelDictation: () {},
  sendStarted: (_) {},
  sendSettled: (_, _) {},
  runAttachAction: (_) {},
  attachFiles: (_, _, _, _) {},
  pasteImages: (_, _, _) {},
  removeAttachment: (_) {},
  attachWebPage: (_, _) async => null,
  readAloud: (_, _) => false,
  stopReadAloud: () {},
  startVoiceCall: () {},
  keepReadingPosition: (_) {},
);

/// Holds a recording's start open while its gate is pending.
final class _HeldRecordingStore extends ComposerDraftStore {
  _HeldRecordingStore(this._database) : super(_database);

  final AppDatabase _database;
  late final held = _HeldRecordings(_database);

  @override
  ComposerRecordingStore get recordings => held;
}

final class _HeldRecordings extends ComposerRecordingStore {
  _HeldRecordings(super.database);

  Completer<void>? gate;

  @override
  Future<ComposerRecordingWriter> begin({
    required String id,
    required String scope,
    required String chatId,
    required void Function() onFailure,
  }) async {
    await gate?.future;
    return super.begin(
      id: id,
      scope: scope,
      chatId: chatId,
      onFailure: onFailure,
    );
  }
}

/// Records the composer's listings of the attach panel, by action id.
class _ListingPage extends NativeChatPage {
  _ListingPage() : super(api: _PageApi());

  final listed = <List<String>>[];

  @override
  void composerAttach(
    List<PlatformKeyboardAttachmentActionConfig>? actions,
    List<PlatformNativeChatTrayItem>? tray,
  ) {
    if (actions != null) listed.add([for (final a in actions) a.id]);
  }
}

final class _NotesOn extends NotesFeatureEnabledNotifier {
  @override
  bool build() => true;
}
