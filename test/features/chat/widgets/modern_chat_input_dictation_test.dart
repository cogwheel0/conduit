import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'dart:typed_data';
import 'package:drift/native.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/voice/recorder_ownership.dart'
    show RecorderBusy;
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import '../../../support/native_database.dart';

import 'package:conduit/features/chat/services/native_stt_service.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/views/native_chat_page_link.dart';
import 'package:conduit/features/chat/widgets/composer_keys.dart';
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

part 'support/modern_chat_input_dictation_fakes.dart';

/// When a finger that holds the microphone lets go, by the touch's own time.
const _held = Duration(seconds: 1);

/// Dictation transcribes into the draft; sending is a separate action.
void main() {
  const model = Model(id: 'alpha', name: 'Alpha');

  late List<String> sends;
  late _Queue queue;
  late _DictatingVoiceInput voice;
  late ProviderContainer container;

  /// Voice calls asked for.
  int calls = 0;

  /// Whether the composer can send at all, as the chat page says it.
  late ValueNotifier<bool> enabled;

  Future<void> pump(
    WidgetTester tester, {
    ComposerDraftContext? draftOwner,
    NativeChatPageLink? nativePage,
    bool notesOn = false,
    VoiceInputService? service,
    Map<String, dynamic>? chatPermissions,
    bool autoSend = false,
    bool holds = false,
    ApiService? account,
    Future<bool> Function(String text)? onPostDraft,
  }) async {
    sends = [];
    calls = 0;
    enabled = ValueNotifier(true);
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
        composerVoiceInputServiceProvider.overrideWithValue(service ?? voice),
        // Only asked whether there is dictation at all.
        voiceInputServiceProvider.overrideWithValue(_DictatingVoiceInput()),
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
        appSettingsProvider.overrideWith(() => _Settings(holds: holds)),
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
            body: ValueListenableBuilder(
              valueListenable: enabled,
              builder: (context, enabled, _) => ModernChatInput(
                enabled: enabled,
                onSendMessage: sends.add,
                onPostDraft: onPostDraft,
                onVoiceCall: chatPermissions == null ? null : () => calls++,
                // As the chat page names it, so text given back reaches it.
                composerTextInsertionTargetId:
                    chatComposerTextInsertionTargetId,
                nativePage: nativePage,
              ),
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

  testWidgets('the keyboard starts and stops dictation, and puts the cursor '
      'in the box', (tester) async {
    await pump(tester);
    final keys = container.read(composerKeysProvider);
    container.read(composerAutofocusEnabledProvider.notifier).set(false);
    await tester.pumpAndSettle();
    keys.shown!.focus();
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.focusNode!.hasFocus, isTrue);

    keys.shown!.dictate();
    await tester.pumpAndSettle();
    expect(voice.listening, isTrue);
    keys.shown!.dictate();
    await tester.pumpAndSettle();
    expect(voice.listening, isFalse);

    // A page over the box, then no box at all.
    unawaited(
      Navigator.of(tester.element(find.byType(ModernChatInput))).push(
        PageRouteBuilder<void>(pageBuilder: (_, _, _) => const SizedBox()),
      ),
    );
    await tester.pumpAndSettle();
    expect(keys.shown, isNull);
    await tester.pumpWidget(const SizedBox());
    expect(keys.shown, isNull);
  });

  testWidgets('the keyboard starts a call only where one is allowed, and '
      'only from an empty box', (tester) async {
    for (final allowed in [true, false]) {
      await pump(tester, chatPermissions: {'stt': false, 'call': allowed});
      final box = container.read(composerKeysProvider).shown!;
      box.call();
      expect(calls, allowed ? 1 : 0);
      await tester.enterText(find.byType(TextField), 'A small garden.');
      box.call();
      expect(calls, allowed ? 1 : 0);
      expect(composerText(tester), 'A small garden.');

      box.dictate();
      await tester.pumpAndSettle();
      expect(voice.listening, isFalse);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('the keyboard starts no call while a dictation is written down', (
    tester,
  ) async {
    await pump(tester, chatPermissions: const {'stt': true, 'call': true});
    await startDictation(tester);
    // It ended by itself, and its last words are with the server.
    voice.transcribing.value = true;
    voice.end();
    await tester.pump();
    expect(find.byKey(callButton), findsNothing);
    container.read(composerKeysProvider).shown!.call();
    expect(calls, 0);

    voice.transcribing.value = false;
    await tester.pumpAndSettle();
    container.read(composerKeysProvider).shown!.call();
    expect(calls, 1);
  });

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

  for (final (what, ends, sent, box) in [
    ('let go of', (TestGesture finger) => finger.up(timeStamp: _held), true, ''),
    (
      'let go of beside it',
      (TestGesture finger) async {
        await finger.moveBy(const Offset(0, -200));
        await finger.up(timeStamp: _held);
      },
      false,
      'A small garden.',
    ),
    (
      'taken from the finger by a phone call',
      (TestGesture finger) => finger.cancel(timeStamp: _held),
      false,
      'A small garden. Add a blue pot.',
    ),
    (
      'taken from the finger at once',
      (TestGesture finger) =>
          finger.cancel(timeStamp: const Duration(milliseconds: 100)),
      false,
      'A small garden. Add a blue pot.',
    ),
  ]) {
    testWidgets('the microphone held to dictate, $what, '
        '${sent ? 'sends' : 'does not send'} the words with Auto-Send, and '
        'leaves "$box"', (tester) async {
      await pump(tester, autoSend: true, holds: true);
      await tester.enterText(find.byType(TextField), 'A small garden.');
      final finger = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic)),
      );
      await tester.pumpAndSettle();
      expect(voice.listening, isTrue);
      expect(voice.listensThroughPauses, isTrue);
      final l10n = AppLocalizations.of(
        tester.element(find.byType(ModernChatInput)),
      )!;
      expect(find.text(l10n.voiceHoldRelease), findsOneWidget);
      voice.transcriptOnStop = 'Add a blue pot.';

      await ends(finger);
      await tester.pumpAndSettle();
      expect(voice.listening, isFalse);
      expect(voice.listensThroughPauses, isFalse);
      expect(find.text(l10n.voiceHoldRelease), findsNothing);
      expect(sends, [if (sent) 'A small garden. Add a blue pot.']);
      expect(composerText(tester), box);
    });
  }

  for (final (what, move, limit, sent, box) in [
    ('let go of', Offset.zero, false, true, ''),
    ('let go of', Offset.zero, true, true, ''),
    (
      'let go of beside it',
      const Offset(0, -200),
      false,
      false,
      'A small garden.',
    ),
    (
      'let go of beside it',
      const Offset(0, -200),
      true,
      false,
      'A small garden.',
    ),
  ]) {
    testWidgets('a held dictation that ended '
        '${limit ? 'at its time limit' : 'by itself'} waits for the finger; '
        '$what, it ${sent ? 'sends' : 'takes back'} the words', (tester) async {
      await pump(tester, autoSend: true, holds: true);
      await tester.enterText(find.byType(TextField), 'A small garden.');
      final finger = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic)),
      );
      await tester.pumpAndSettle();
      voice
        ..say('Add a blue pot.')
        ..end(complete: !limit, atLimit: limit);
      await tester.pumpAndSettle();
      expect(sends, isEmpty);
      expect(composerText(tester), 'A small garden. Add a blue pot.');

      if (move != Offset.zero) await finger.moveBy(move);
      await finger.up(timeStamp: _held);
      await tester.pumpAndSettle();
      expect(sends, [if (sent) 'A small garden. Add a blue pot.']);
      expect(composerText(tester), box);
    });
  }

  testWidgets('a press on the microphone that began no dictation takes back '
      'none', (tester) async {
    await pump(tester, holds: true);
    // Begun by its key; the press comes before the button gives way to Stop.
    container.read(composerKeysProvider).shown!.dictate();
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await finger.moveBy(const Offset(0, -200));
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(voice.listening, isTrue);
    expect(voice.cancelCalls, 0);
    voice
      ..say('Add a blue pot.')
      ..end();
    await tester.pumpAndSettle();
    expect(composerText(tester), 'Add a blue pot.');
  });

  testWidgets('a press on the microphone lets go after the dictation it found '
      'has ended by itself, and begins none', (tester) async {
    await pump(tester, holds: true);
    container.read(composerKeysProvider).shown!.dictate();
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await tester.pumpAndSettle();
    expect(voice.listening, isTrue);
    voice
      ..say('Add a blue pot.')
      ..end();
    await tester.pumpAndSettle();
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(voice.listening, isFalse);
    expect(composerText(tester), 'Add a blue pot.');
  });

  for (final beside in [false, true]) {
    testWidgets('a held dictation at its time limit, let go of '
        '${beside ? 'beside' : 'on'} the button before the server has its '
        'audio, ${beside ? 'is thrown away' : 'is sent'}', (tester) async {
      await pump(tester, autoSend: true, holds: true);
      await tester.enterText(find.byType(TextField), 'A small garden.');
      final finger = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic)),
      );
      await tester.pumpAndSettle();
      final stop = find.byKey(const ValueKey('composer-dictation-stop-button'));
      expect(stop, findsOneWidget);
      voice.onHeldAtLimit!();
      await tester.pumpAndSettle();
      expect(stop, findsNothing);
      expect(voice.listensThroughPauses, isTrue);

      if (beside) await finger.moveBy(const Offset(0, -200));
      await finger.up(timeStamp: _held);
      await tester.pumpAndSettle();
      expect(voice.listensThroughPauses, isFalse);
      expect(voice.cancelCalls, beside ? 1 : 0);
      expect(sends, isEmpty);
      voice
        ..say('Add a blue pot.')
        ..end(complete: false, atLimit: true);
      await tester.pumpAndSettle();
      expect(sends, [if (!beside) 'A small garden. Add a blue pot.']);
      expect(composerText(tester), beside ? 'A small garden.' : '');
    });
  }

  testWidgets('a held dictation at its time limit is thrown away by sliding '
      'off, its recording too, also when another could not begin meanwhile', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    Future<void> saved(bool Function(int bytes) until) => pumpDatabaseOperation(
      tester,
      () => store.recordings
          .watch('new:', '')
          .firstWhere(
            (rows) => until(rows.fold(0, (sum, row) => sum + row.byteCount)),
          ),
    );
    try {
      await pump(
        tester,
        holds: true,
        draftOwner: _newChatOf(store),
      );
      final finger = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic)),
      );
      await pumpDatabaseOperation(tester, () => voice.recordingReady.future);
      await tester.pumpAndSettle();
      voice.recording!.add(Uint8List.fromList([1, 2]));
      await voice.recording!.close();
      await saved((bytes) => bytes > 0);
      voice.onHeldAtLimit!();
      await tester.pumpAndSettle();
      voice.busy = true;
      container.read(composerKeysProvider).shown!.dictate();
      await tester.pumpAndSettle();

      await finger.moveBy(const Offset(0, -200));
      await finger.up(timeStamp: _held);
      await tester.pumpAndSettle();
      expect(voice.cancelCalls, 1);
      await saved((bytes) => bytes == 0);
      await tester.pump(const Duration(seconds: 6));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });

  testWidgets('a held dictation at its time limit ends with Cancel, the finger '
      'still down', (tester) async {
    final page = _CoveringPage();
    await pump(tester, autoSend: true, holds: true, nativePage: page);
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await tester.pumpAndSettle();
    voice.onHeldAtLimit!();
    await tester.pumpAndSettle();
    unawaited(page.composer!.cancelDictation());
    await tester.pumpAndSettle();
    expect(voice.cancelCalls, 1);
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    expect(page.sent, isEmpty);
  });

  testWidgets('a dictation begun by a tap keeps what its time limit cut off in '
      'the box, with Hold to Talk and Auto-Send', (tester) async {
    await pump(tester, autoSend: true, holds: true);
    await startDictation(tester);
    voice
      ..say('Add a blue pot.')
      ..end(complete: false, atLimit: true);
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    expect(composerText(tester), 'Add a blue pot.');
  });

  testWidgets('a held dictation broken off by an error is not sent as the '
      'button is let go of', (tester) async {
    await pump(tester, autoSend: true, holds: true);
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await tester.pumpAndSettle();
    voice
      ..say('Add a blue pot.')
      ..fail(StateError('noise'));
    await tester.pumpAndSettle();
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(sends, isEmpty);
    expect(composerText(tester), 'Add a blue pot.');
    await tester.pump(const Duration(seconds: 6));
  });

  for (final beside in [true, false]) {
    testWidgets('a press lets go of the dictation it began, not of one that '
        'took its place, ${beside ? 'beside' : 'on'} the button', (
      tester,
    ) async {
      await pump(tester, autoSend: true, holds: true);
      final dictate = container.read(composerKeysProvider).shown!.dictate;
      final finger = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic)),
      );
      await tester.pumpAndSettle();
      dictate();
      await tester.pumpAndSettle();
      expect(voice.listening, isFalse);
      dictate();
      await tester.pumpAndSettle();
      expect(voice.listening, isTrue);

      if (beside) await finger.moveBy(const Offset(0, -200));
      await finger.up(timeStamp: _held);
      await tester.pumpAndSettle();
      expect(voice.listening, isTrue);
      expect(voice.cancelCalls, 0);
      voice
        ..say('Add a blue pot.')
        ..end();
      await tester.pumpAndSettle();
      expect(sends, ['Add a blue pot.']);
    });
  }

  testWidgets('a dictation that took the place of a held one goes by itself, '
      'the finger still down', (tester) async {
    await pump(tester, autoSend: true, holds: true);
    final dictate = container.read(composerKeysProvider).shown!.dictate;
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await tester.pumpAndSettle();
    dictate();
    await tester.pumpAndSettle();
    dictate();
    await tester.pumpAndSettle();
    voice
      ..say('Add a blue pot.')
      ..end();
    await tester.pumpAndSettle();
    expect(sends, ['Add a blue pot.']);
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(sends, hasLength(1));
  });

  testWidgets('a message box that goes while its microphone is held lets the '
      'next dictation end at a pause', (tester) async {
    await pump(tester, holds: true);
    final finger = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic)),
    );
    await tester.pumpAndSettle();
    expect(voice.listensThroughPauses, isTrue);
    await tester.pumpWidget(const SizedBox());
    await finger.up(timeStamp: _held);
    await tester.pumpAndSettle();
    expect(voice.listensThroughPauses, isFalse);
  });

  testWidgets('with Hold to Talk, a tap on the microphone dictates until Stop, '
      'as without it', (tester) async {
    await pump(tester, holds: true);
    await startDictation(tester);
    voice.transcriptOnStop = 'Add a blue pot.';
    await tester.tap(
      find.byKey(const ValueKey('composer-dictation-stop-button')),
    );
    await tester.pumpAndSettle();
    expect(composerText(tester), 'Add a blue pot.');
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
      'are not complete, for another chat or model, in a channel, and with '
      'nothing said', (tester) async {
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
    ]) {
      await pump(
        tester,
        autoSend: true,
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
      var emptied = false;
      container.read(messageBoxesProvider).whenEmpty(() => emptied = true);
      act();
      await tester.pumpAndSettle();
      if (kept.isEmpty) expect(emptied, isTrue, reason: what);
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
      'the box, also while an answer runs and under the native page', (
    tester,
  ) async {
    for (final (busy, page) in [
      (_idle, null),
      (_answering, null),
      (_answering, _CoveringPage()),
    ]) {
      await pump(tester, autoSend: true, nativePage: page);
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
      expect(page?.sent ?? const [], isEmpty);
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

  testWidgets('with Auto-Send, the native page sends the words, and only if all '
      'still holds once it can', (tester) async {
    for (final (what, meanwhile) in <(String, void Function())>[
      ('nothing', () {}),
      (
        'another model',
        () => container
            .read(selectedModelProvider.notifier)
            .set(const Model(id: 'beta', name: 'Beta')),
      ),
      (
        'another chat',
        () => container
            .read(activeConversationProvider.notifier)
            .set(_stored('chat-b')),
      ),
      (
        'a new upload',
        () => container.read(attachedFilesProvider.notifier).state = [
          FileUploadState(
            file: File('/synthetic/tray/reeds.png'),
            fileName: 'reeds.png',
            fileSize: 3,
            progress: 0.5,
            status: FileUploadStatus.uploading,
          ),
        ],
      ),
    ]) {
      final page = _CoveringPage()..meanwhile = meanwhile;
      await pump(tester, autoSend: true, nativePage: page);
      await startDictation(tester);
      voice
        ..say('Blue pots')
        ..end();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(page.sent, [if (what == 'nothing') 'Blue pots'], reason: what);
      expect(sends, isEmpty, reason: what);
      expect(composerText(tester), what == 'another chat' ? '' : 'Blue pots');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('with Auto-Send, words wait in the box while Send is off, as '
      'while a temporary chat is saved', (tester) async {
    for (final page in [null, _CoveringPage()]) {
      await pump(tester, autoSend: true, nativePage: page);
      await startDictation(tester);
      enabled.value = false;
      await tester.pump();
      voice
        ..say('Blue pots')
        ..end();
      await tester.pumpAndSettle();
      expect(page?.sent ?? const [], isEmpty);
      expect(sends, isEmpty);
      expect(composerText(tester), 'Blue pots');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }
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
    final owner = _newChatOf(store);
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
    final owner = _newChatOf(store);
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
    final owner = _newChatOf(store);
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
      'ANDROID_SPEECH_13',
      true,
      "Speech recognition for this language isn't on this device. Download it "
          "in Android's settings, or choose another language.",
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
