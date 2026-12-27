import 'dart:async';

import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/widgets/composer_recordings.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart'
    show LocalTranscriptionUnavailable;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';

class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

class _HeldStore extends ComposerDraftStore {
  _HeldStore(super.db) : _recordings = _HeldRecordingStore(db);
  final _HeldRecordingStore _recordings;
  @override
  _HeldRecordingStore get recordings => _recordings;
}

class _HeldRecordingStore extends ComposerRecordingStore {
  _HeldRecordingStore(super.db);
  final readEntered = Completer<void>();
  final readMayFinish = Completer<void>();
  @override
  Future<Uint8List> readPcm(String id) async {
    readEntered.complete();
    await readMayFinish.future;
    return super.readPcm(id);
  }
}

void main() {
  const channel = MethodChannel('app.cogwheel.conduit/native_stt');
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  testWidgets('sending audio retires its pending retry and ignores late text', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (
        backend: 'account',
        account: 'sample',
        principal: 'reader',
        session: null,
      ),
      scope: 'chat',
      chatId: 'tiles',
      store: store,
      temporary: false,
    );
    final replies = <Completer<String>>[];
    final cancelled = <String>[];
    final inserted = <String>[];
    final busy = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelRecordingTranscription') {
        cancelled.add((call.arguments as Map)['requestId'] as String);
        return null;
      }
      final reply = Completer<String>();
      replies.add(reply);
      return reply.future;
    });
    final container = ProviderContainer(
      overrides: [
        composerDraftContextProvider.overrideWithValue(owner),
        appSettingsProvider.overrideWith(_Settings.new),
        serverSpeechProviderProvider.overrideWithValue(null),
        recordingLocalUnavailableProvider.overrideWith((_) async => null),
      ],
    );
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> add(String id) => pumpDatabaseOperation(tester, () async {
      final writer = await store.recordings.begin(
        id: id,
        scope: 'chat',
        chatId: 'tiles',
        onFailure: () => fail('Save failed'),
      );
      writer.add(Uint8List.fromList([1, 0, 2, 0]));
      await writer.close();
    });
    try {
      await pumpDatabaseOperation(
        tester,
        () => db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'tiles',
                title: 'Tiles',
                createdAt: 1,
                updatedAt: 1,
              ),
            ),
      );
      await add('first');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ComposerRecordings(
                owner: owner,
                onInsert: inserted.add,
                onTranscribingChanged: (_, value) => busy.add(value),
              ),
            ),
          ),
        ),
      );
      await settle();
      Future<void> retry() async {
        await tester.tap(find.byIcon(Icons.more_horiz));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Transcribe on Device').last);
        await settle();
      }

      await retry();
      expect(replies, hasLength(1));
      await pumpDatabaseOperation(
        tester,
        () => store.recordings.discard('first'),
      );
      await settle();
      expect(cancelled, hasLength(1));
      await add('second');
      await settle();
      await retry();
      expect(replies, hasLength(2));
      replies.first.complete('retired text');
      await settle();
      expect(find.text('retired text'), findsNothing);
      // The retired completion must not clear the second attempt's busy state.
      expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);
      replies.last.complete('four amber tiles');
      await settle();
      expect(inserted, ['four amber tiles']);
      expect(busy, [true, false, true, false]);
      expect(find.text('Insert transcription'), findsNothing);
      await pumpDatabaseOperation(
        tester,
        () => store.recordings.discard('second'),
      );
      await settle();
      expect(find.text('four amber tiles'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump();
      await pumpDatabaseOperation(tester, db.close);
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  testWidgets(
    'leaving while audio loads never starts a stale native transcription',
    (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final store = _HeldStore(db);
      final ComposerDraftContext owner = (
        owner: (
          backend: 'account',
          account: 'sample',
          principal: 'reader',
          session: null,
        ),
        scope: 'chat',
        chatId: 'tiles',
        store: store,
        temporary: false,
      );
      final replies = <Completer<String>>[];
      final cancelled = <String>[];
      final inserted = <String>[];
      final busy = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancelRecordingTranscription') {
          cancelled.add((call.arguments as Map)['requestId'] as String);
          return null;
        }
        final reply = Completer<String>();
        replies.add(reply);
        return reply.future;
      });
      final container = ProviderContainer(
        overrides: [
          composerDraftContextProvider.overrideWithValue(owner),
          appSettingsProvider.overrideWith(_Settings.new),
          serverSpeechProviderProvider.overrideWithValue(null),
          recordingLocalUnavailableProvider.overrideWith((_) async => null),
        ],
      );
      Future<void> settle() async {
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> add(String id) => pumpDatabaseOperation(tester, () async {
        final writer = await store.recordings.begin(
          id: id,
          scope: 'chat',
          chatId: 'tiles',
          onFailure: () => fail('Save failed'),
        );
        writer.add(Uint8List.fromList([1, 0, 2, 0]));
        await writer.close();
      });
      try {
        await pumpDatabaseOperation(
          tester,
          () => db
              .into(db.chats)
              .insert(
                ChatsCompanion.insert(
                  id: 'tiles',
                  title: 'Tiles',
                  createdAt: 1,
                  updatedAt: 1,
                ),
              ),
        );
        await add('first');
        store.recordings.noteFailure('first', ComposerRecordingFailure.capture);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: ComposerRecordings(
                  owner: owner,
                  onInsert: inserted.add,
                  onTranscribingChanged: (_, value) => busy.add(value),
                ),
              ),
            ),
          ),
        );
        await settle();
        await tester.tap(find.byIcon(Icons.more_horiz));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Transcribe on Device').last);
        await pumpDatabaseOperation(
          tester,
          () => store.recordings.readEntered.future,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        store.recordings.readMayFinish.complete();
        await settle();
        expect(replies, isEmpty);
        expect(inserted, isEmpty);
        // A retry that never ran keeps what went wrong.
        expect(
          store.recordings.failureOf('first'),
          ComposerRecordingFailure.capture,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump();
        await pumpDatabaseOperation(tester, db.close);
        messenger.setMockMethodCallHandler(channel, null);
      }
    },
  );

  testWidgets('the row shows the newest failure the core holds, and what '
      'is left when another UI clears it', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final ComposerDraftContext owner = (
      owner: (
        backend: 'account',
        account: 'sample',
        principal: 'reader',
        session: null,
      ),
      scope: 'chat',
      chatId: 'kites',
      store: store,
      temporary: false,
    );
    final heard = <List<int>>[];
    final inserted = <String>[];
    var asked = Completer<void>();
    var succeed = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'transcribeRecording') return null;
      heard.add((call.arguments as Map)['pcm'] as List<int>);
      asked.complete();
      if (succeed) return 'Words said here.';
      throw PlatformException(code: 'TRANSCRIPTION_FAILED');
    });
    final shared = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        composerDraftContextProvider.overrideWithValue(owner),
        appSettingsProvider.overrideWith(_Settings.new),
        serverSpeechProviderProvider.overrideWithValue(null),
        recordingLocalUnavailableProvider.overrideWith((_) async => null),
        recordingShareProvider.overrideWithValue((_) async {
          shared.complete();
          throw StateError('the share sheet could not open');
        }),
      ],
    );

    Future<void> showRow() async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ComposerRecordings(owner: owner, onInsert: inserted.add),
            ),
          ),
        ),
      );
      await pumpDatabaseOperation(
        tester,
        () => container.read(composerRecordingFailuresProvider(owner).future),
      );
      await tester.pump();
    }

    Future<void> note(String id, ComposerRecordingFailure kind) async {
      store.recordings.noteFailure(id, kind);
      await tester.pumpAndSettle();
    }

    Future<void> openError() async {
      await tester.tap(find.byKey(const ValueKey('recording-error')));
      await tester.pumpAndSettle();
    }

    /// The recording the shown error's Transcribe on Device asks for.
    Future<List<int>> retried() async {
      asked = Completer<void>();
      await openError();
      await tester.tap(find.text('Transcribe on Device').last);
      await pumpDatabaseOperation(tester, () => asked.future);
      await tester.pumpAndSettle();
      return heard.last;
    }

    Future<void> record(String id, List<int> pcm) async {
      final writer = await store.recordings.begin(
        id: id,
        scope: 'chat',
        chatId: 'kites',
        onFailure: () => fail('Save failed'),
      );
      writer.add(Uint8List.fromList(pcm));
      await writer.close();
    }

    try {
      await pumpDatabaseOperation(tester, () async {
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'kites',
                title: 'Kites',
                createdAt: 1,
                updatedAt: 1,
              ),
            );
        await record('red-kite', [1, 0, 2, 0]);
        await record('blue-kite', [3, 0, 4, 0]);
      });
      // Noted by a dictation before the row is drawn, in its own words.
      await note('red-kite', ComposerRecordingFailure.capture);
      await showRow();
      await openError();
      expect(
        find.text('Recording interrupted. Saved audio may be incomplete.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await showRow();

      // Red fails again after blue: red is the newest, though its kind did
      // not change.
      await note('red-kite', ComposerRecordingFailure.transcription);
      await note('blue-kite', ComposerRecordingFailure.transcription);
      await note('red-kite', ComposerRecordingFailure.transcription);
      expect(await retried(), [1, 0, 2, 0]);

      // Another UI transcribes red: the row shows what is left, as a row
      // opened now would.
      store.recordings.clearFailure('red-kite');
      await tester.pumpAndSettle();
      expect(find.text('Error'), findsOneWidget);
      expect(await retried(), [3, 0, 4, 0]);

      store.recordings.clearFailure('blue-kite');
      await tester.pumpAndSettle();
      expect(find.text('Error'), findsNothing);

      // A failure noted before its recording is listed joins as the older
      // one: the newer stays shown.
      await note('green-kite', ComposerRecordingFailure.transcription);
      await note('blue-kite', ComposerRecordingFailure.transcription);
      await pumpDatabaseOperation(
        tester,
        () => record('green-kite', [5, 0, 6, 0]),
      );
      await tester.pumpAndSettle();
      expect(await retried(), [3, 0, 4, 0]);

      // Blue is transcribed here: green, still failed, shows again.
      succeed = true;
      expect(await retried(), [3, 0, 4, 0]);
      succeed = false;
      expect(inserted, ['Words said here.']);
      expect(find.text('Error'), findsOneWidget);
      expect(await retried(), [5, 0, 6, 0]);

      // Red, whose failure another UI cleared, is discarded here: green
      // stays shown.
      await note('red-kite', ComposerRecordingFailure.transcription);
      store.recordings.clearFailure('red-kite');
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_horiz).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard Recording').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard Recording').last);
      await pumpDatabaseOperation(
        tester,
        () => store.recordings
            .watch('chat', 'kites')
            .firstWhere((rows) => rows.every((row) => row.id != 'red-kite')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Error'), findsOneWidget);
      expect(await retried(), [5, 0, 6, 0]);

      // An Export error here, then a failure noted earlier joins the draft
      // (another chat's recordings moved into this one): the Export error
      // is newer, and stays.
      store.recordings.clearFailure('green-kite');
      await note('gold-kite', ComposerRecordingFailure.transcription);
      await tester.tap(find.byIcon(Icons.more_horiz).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export Recording').last);
      await pumpDatabaseOperation(tester, () => shared.future);
      await tester.pumpAndSettle();
      await pumpDatabaseOperation(
        tester,
        () => record('gold-kite', [7, 0, 8, 0]),
      );
      await tester.pumpAndSettle();
      await openError();
      expect(
        find.text('Could not export this recording. Try again.'),
        findsOneWidget,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump();
      await pumpDatabaseOperation(tester, db.close);
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  testWidgets('Transcribe on Device is dimmed with why where it cannot run, '
      'and offered once it can', (tester) async {
    const ComposerDraftContext owner = (
      owner: (
        backend: 'account',
        account: 'sample',
        principal: 'reader',
        session: null,
      ),
      scope: 'chat',
      chatId: 'kites',
      store: null,
      temporary: false,
    );
    LocalTranscriptionUnavailable? reason;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          composerDraftContextProvider.overrideWithValue(owner),
          appSettingsProvider.overrideWith(_Settings.new),
          recordingLocalUnavailableProvider.overrideWith((_) async => reason),
          composerRecordingsProvider(owner).overrideWith(
            (_) => Stream.value([
              const ComposerRecording(
                id: 'red-kite',
                scope: 'chat',
                chatId: 'kites',
                createdAt: 1,
                byteCount: 32000,
              ),
            ]),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ComposerRecordings(owner: owner, onInsert: (_) {}),
          ),
        ),
      ),
    );

    // Each time as the app comes back, as from the system's Settings.
    for (final (why, words) in [
      (
        LocalTranscriptionUnavailable.needsNewerSystem,
        'Needs Android 12 or later',
      ),
      (
        LocalTranscriptionUnavailable.languageNotSupported,
        'Not available for this language',
      ),
      (
        LocalTranscriptionUnavailable.permissionDenied,
        'Speech Recognition is off for Conduit in Settings',
      ),
      (
        LocalTranscriptionUnavailable.notInThisBuild,
        'Not available on this device',
      ),
      (null, null),
    ]) {
      reason = why;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      final item = find.ancestor(
        of: find.text('Transcribe on Device'),
        matching: find.byWidgetPredicate((it) => it is PopupMenuItem),
      );
      expect(
        tester.widget<PopupMenuItem<Object?>>(item).enabled,
        words == null,
        reason: why?.name,
      );
      if (words != null) expect(find.text(words), findsOneWidget);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
    }
  });
}
