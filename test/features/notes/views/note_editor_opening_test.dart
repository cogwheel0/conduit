import 'dart:async';

import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/notes/utils/note_editor_address.dart';
import 'package:conduit/features/notes/utils/note_from_chat.dart';
import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/notes/widgets/note_file_attachment.dart';
import 'package:conduit/features/notes/widgets/note_floating_actions.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sync_meta_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_conflict_copy.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart'
    show CNToolbar, CNToolbarButton, CNToolbarMenu;
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/attached_router.dart';
import '../../../support/native_platform_views.dart';

const _tides = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  set now(bool online) => state = online;
}

class _QuietSyncEngine extends SyncEngine {
  @override
  Future<void> sendRestingNotes() async {}
  @override
  Future<void> drainNow() async {}
  @override
  Future<void> drainOutbox() async {}
  /// The list of notes can't be read: a note found gone is let go of later.
  static bool listFails = false;
  @override
  Future<void> letGoneNotesGo({String? found}) async {
    if (listFails) return;
    await ref
        .read(appDatabaseProvider)!
        .notesDao
        .letGoneNoteGo(found!, accountId: 'ada');
  }
}

class _Notes extends ApiService {
  _Notes()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.com',
        ),
        workerManager: WorkerManager(),
      );

  String title = 'Tide times';
  String text = 'High at six';
  int updatedAt = 1713786305000000000;
  bool writeAccess = true;
  DioException? fails;

  /// Its files, as a server before 0.12.5 lists them.
  List<Map<String, dynamic>>? files;

  /// While set, its answer is on the way.
  Completer<void>? held;

  /// What the model was asked to enhance.
  final enhances = <String>[];

  /// What the model writes, once it has.
  Completer<String>? written;

  @override
  Future<String?> enhanceNoteContent(String content, {required String modelId}) {
    enhances.add(content);
    return written!.future;
  }

  @override
  Future<String?> generateNoteTitle(String content, {required String modelId}) =>
      written!.future;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    await held?.future;
    if (fails case final error?) throw error;
    return {
      'id': id,
      'user_id': writeAccess ? 'ada' : 'bo',
      'title': title,
      'write_access': writeAccess,
      'data': {
        'content': {'md': text, 'html': '', 'json': null},
        'files': ?files,
      },
      'meta': <String, dynamic>{},
      'access_grants': <Map<String, dynamic>>[],
      'created_at': 1713786305000000000,
      'updated_at': updatedAt,
    };
  }
}

/// Dictation that hands over its last words as it stops.
class _Voice extends VoiceInputService {
  StreamController<String>? run;

  /// None where nothing was heard.
  String? lastWords = 'and the last words';

  /// While set, it is not listening yet.
  Completer<void>? beginning;

  /// While set, its last words are on the way.
  Completer<void>? ending;

  @override
  bool get isSupportedPlatform => true;

  @override
  Stream<String> get textStream => run?.stream ?? const Stream<String>.empty();

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async => true;

  @override
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    await beginning?.future;
    return (run = StreamController<String>.broadcast()).stream;
  }

  @override
  Future<void> stopListening() async {
    final current = run;
    run = null;
    await ending?.future;
    if (lastWords case final words?) {
      current?.add(words);
      await current?.close();
    }
  }

  @override
  Future<void> dispose() async {}
}

DioException _failure({int? status, Object? body}) {
  final request = RequestOptions(path: '/api/v1/notes/$_tides');
  return DioException(
    requestOptions: request,
    type: status == null
        ? DioExceptionType.connectionError
        : DioExceptionType.badResponse,
    response: status == null
        ? null
        : Response(requestOptions: request, statusCode: status, data: body),
  );
}

void main() {
  late AppDatabase db;
  late _Notes api;
  late _Voice voice;
  late ProviderContainer container;
  late ValueNotifier<bool> inView;

  setUp(() {
    inView = ValueNotifier(true);
    addTearDown(inView.dispose);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _Notes();
    voice = _Voice();
    addTearDown(api.dispose);
    container = ProviderContainer(
      retry: retryUnlessTailscaleRefused,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
        syncEngineProvider.overrideWith(_QuietSyncEngine.new),
        accountVoiceInputServiceProvider.overrideWithValue(voice),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'gull', name: 'Gull'),
        ),
        workspacePrincipalLookupProvider.overrideWithValue(
          WorkspacePrincipalLookup(
            fetchUser: (_) async => null,
            fetchGroups: () async => const [],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<AppLocalizations> open(
    WidgetTester tester, {
    String id = _tides,
  }) async {
    final router = GoRouter(
      initialLocation: Routes.notePath(id),
      routes: [
        GoRoute(
          path: Routes.noteEditor,
          builder: (_, state) => NoteEditorPage(
            key: noteEditorKey(state.pathParameters['id']!, fromChat: false),
            noteId: state.pathParameters['id']!,
          ),
        ),
      ],
    );
    attachRouterForTest(router);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: ValueListenableBuilder(
          valueListenable: inView,
          builder: (_, inView, child) =>
              TickerMode(enabled: inView, child: child!),
          child: MaterialApp.router(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
            builder: (_, child) => LegacyDesignCompatibility(child: child!),
          ),
        ),
      ),
    );
    await settle(tester);
    return AppLocalizations.of(tester.element(find.byType(NoteEditorPage)))!;
  }

  Future<void> close(WidgetTester tester) =>
      tester.pumpWidget(const SizedBox.shrink());

  String shown(WidgetTester tester) => tester
      .widget<FleatherEditor>(find.byType(FleatherEditor))
      .controller
      .document
      .toPlainText()
      .trim();

  testWidgets('a note changed elsewhere since it was last open shows the '
      'change', (tester) async {
    await open(tester);
    expect(shown(tester), 'High at six');
    await close(tester);

    api
      ..text = 'High at seven'
      ..updatedAt += 60000000000;
    await open(tester);
    expect(shown(tester), 'High at seven');
    await close(tester);
  });

  group('a note stored here is shown while its server is asked', () {
    FleatherController editor(WidgetTester tester) =>
        tester.widget<FleatherEditor>(find.byType(FleatherEditor)).controller;

    bool readOnly(WidgetTester tester) =>
        tester.widget<FleatherEditor>(find.byType(FleatherEditor)).readOnly;

    /// Opened again with the server's answer on the way.
    Future<AppLocalizations> openStored(WidgetTester tester) async {
      await open(tester);
      await close(tester);
      api.held = Completer<void>();
      final l10n = await open(tester);
      expect(shown(tester), 'High at six');
      expect(readOnly(tester), isFalse);
      return l10n;
    }

    Future<void> answer(WidgetTester tester) async {
      api.held!.complete();
      api.held = null;
      await settle(tester);
    }

    void type(WidgetTester tester, int at, String text) => editor(
      tester,
    ).replaceText(at, 0, text, selection: TextSelection.collapsed(offset: at));

    Future<List<String>> copies() async => [
      for (final row in await db.select(db.notes).get())
        if (row.isConflictCopy)
          Note.fromJson(noteRowToServer(row)).markdownContent,
    ];

    testWidgets('also by the id it had before its server took it', (
      tester,
    ) async {
      await open(tester);
      await close(tester);
      await db.syncMetaDao.setValue(
        SyncMetaDao.noteRemapKey('local:copy'),
        _tides,
      );
      api.held = Completer<void>();
      await open(tester, id: 'local:copy');
      expect(shown(tester), 'High at six');
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await answer(tester);
      expect(shown(tester), 'High at seven');
      await close(tester);
    });

    testWidgets('and stays as it is when the answer is the same', (
      tester,
    ) async {
      await openStored(tester);
      final before = editor(tester);
      before.updateSelection(const TextSelection.collapsed(offset: 4));
      await answer(tester);
      expect(editor(tester), same(before));
      expect(before.selection, const TextSelection.collapsed(offset: 4));
      await close(tester);
    });

    testWidgets('and takes other words with the caret where it was', (
      tester,
    ) async {
      await openStored(tester);
      editor(tester).updateSelection(const TextSelection.collapsed(offset: 11));
      api
        ..text = 'Always high at six'
        ..updatedAt += 60000000000;
      await answer(tester);
      expect(shown(tester), 'Always high at six');
      expect(editor(tester).selection.baseOffset, 18);
      await close(tester);
    });

    testWidgets('and keeps what was typed meanwhile', (tester) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump();
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await answer(tester);
      expect(shown(tester), 'High at six sharp');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(shown(tester), 'High at six sharp');
      expect(find.text(l10n.noteCopyKept), findsOneWidget);
      expect(await copies(), ['High at seven']);

      await tester.pump(kNoteRest);
      await settle(tester);
      expect(shown(tester), 'High at six sharp');
      await tester.tap(find.text(l10n.done));
      await settle(tester);
      expect(find.text(l10n.noteCopyKept), findsNothing);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and keeps what was typed and stored meanwhile until the '
        'writing rests', (tester) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await answer(tester);
      expect(shown(tester), 'High at six sharp');
      expect(find.text(l10n.noteShownInCopy), findsOneWidget);
      expect(await copies(), ['High at six sharp']);

      await tester.pump(kNoteRest - const Duration(seconds: 2));
      expect(shown(tester), 'High at six sharp');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(shown(tester), 'High at seven');
      expect(find.text(l10n.noteShownInCopy), findsNothing);
      expect(find.text(l10n.noteCopyKept), findsOneWidget);
      await tester.tap(find.text(l10n.noteOpenCopy));
      await settle(tester);
      expect(shown(tester), 'High at six sharp');
      expect(find.text(l10n.noteCopyKept), findsNothing);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and says where a sync kept what was typed in a copy, once its '
        'answer is long in', (tester) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump(const Duration(seconds: 1));
      await answer(tester);
      expect(find.text(l10n.noteShownInCopy), findsNothing);

      // Sending what was typed, the sync finds another text there.
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await db.notesDao.mergeServerNote(
        serverRaw: await api.getNoteById(_tides),
        readerId: 'ada',
      );
      await settle(tester);
      expect(await copies(), ['High at six sharp']);
      expect(shown(tester), 'High at six sharp');
      expect(find.text(l10n.noteShownInCopy), findsOneWidget);

      await tester.pump(kNoteRest);
      await settle(tester);
      expect(shown(tester), 'High at seven');
      expect(find.text(l10n.noteCopyKept), findsOneWidget);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and written on in, the text shown becomes the note, the '
        'other one its copy', (tester) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await answer(tester);
      type(tester, 17, ' today');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text(l10n.noteShownInCopy), findsNothing);
      expect(find.text(l10n.noteCopyKept), findsOneWidget);
      expect(await copies(), contains('High at seven'));
      await tester.pump(kNoteRest);
      await settle(tester);
      expect(shown(tester), 'High at six sharp today');
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and closes to edits when the right is gone', (tester) async {
      final l10n = await openStored(tester);
      api.writeAccess = false;
      await answer(tester);
      expect(shown(tester), 'High at six');
      expect(readOnly(tester), isTrue);
      expect(find.text(l10n.noteAccessRevokedNotice), findsNothing);
      await close(tester);
    });

    testWidgets('and offers what was typed until the right was found gone', (
      tester,
    ) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump();
      api.writeAccess = false;
      await answer(tester);
      expect(shown(tester), 'High at six sharp');
      expect(readOnly(tester), isTrue);
      expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
      await close(tester);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('and goes on where the right to edit is back', (tester) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      api.writeAccess = false;
      await answer(tester);
      await close(tester);

      api
        ..writeAccess = true
        ..held = Completer<void>();
      await open(tester);
      expect(shown(tester), 'High at six sharp');
      expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
      await answer(tester);
      expect(shown(tester), 'High at six sharp');
      expect(readOnly(tester), isFalse);
      expect(find.text(l10n.noteAccessRevokedNotice), findsNothing);
      await close(tester);
      await tester.pump(const Duration(seconds: 1));
    });

    for (final typed in [false, true]) {
      testWidgets('and says at once that it was deleted'
          '${typed ? ', going on in what was typed' : ''}', (tester) async {
        final l10n = await openStored(tester);
        if (typed) {
          type(tester, 11, ' sharp');
          await tester.pump(const Duration(seconds: 1));
          await settle(tester);
        }
        api.fails = _failure(status: 404, body: const {'detail': 'Not found'});
        await answer(tester);
        expect(shown(tester), typed ? 'High at six sharp' : 'High at six');
        expect(
          find.textContaining(l10n.noteNotFound),
          typed ? findsNothing : findsOneWidget,
        );
        expect(readOnly(tester), isFalse);
        expect(await copies(), [if (typed) 'High at six sharp']);
        await close(tester);
        await tester.pump(const Duration(seconds: 10));
      });
    }

    for (final saved in [false, true]) {
      testWidgets('and keeps what was typed${saved ? ' and stored' : ''} until '
          'it was found that it may not be read', (tester) async {
        final l10n = await openStored(tester);
        type(tester, 11, ' sharp');
        await tester.pump(Duration(seconds: saved ? 1 : 0));
        if (saved) await settle(tester);
        api.fails = _failure(status: 403, body: const {'detail': 'Forbidden'});
        await answer(tester);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(shown(tester), 'High at six sharp');
        expect(readOnly(tester), isTrue);
        expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
        expect(find.text(l10n.noteDiscardChanges), findsOneWidget);

        // Given up, nothing of the note is left to see.
        await tester.tap(find.text(l10n.noteDiscardChanges));
        await settle(tester);
        expect(find.byType(FleatherEditor), findsNothing);
        await close(tester);
        await tester.pump(const Duration(seconds: 10));
      });
    }

    for (final title in [false, true]) {
      testWidgets('and takes no ${title ? 'title' : 'text'} of a model once the '
          'right is gone', (tester) async {
        final l10n = await openStored(tester);
        final actions = tester.widget<NoteFloatingActions>(
          find.byType(NoteFloatingActions),
        );
        api.written = Completer<String>();
        (title ? actions.onGenerateTitle : actions.onEnhance)();
        await tester.pump();
        api.writeAccess = false;
        await answer(tester);
        api.written!.complete('High at noon');
        await settle(tester);
        expect(shown(tester), 'High at six');
        expect(find.text('High at noon'), findsNothing);
        expect(
          find.text(
            title ? l10n.failedToGenerateTitle : l10n.failedToEnhanceNote,
          ),
          findsOneWidget,
        );
        await close(tester);
        await tester.pump(const Duration(seconds: 10));
      });
    }

    group('while a model is at work on it,', () {
      NoteFloatingActions actions(WidgetTester tester) => tester.widget(
        find.byType(NoteFloatingActions),
      );

      Future<void> enhance(WidgetTester tester) async {
        api.written = Completer<String>();
        actions(tester).onEnhance();
        await tester.pump();
      }

      Future<void> writes(WidgetTester tester, String words) async {
        api.written!.complete(words);
        await settle(tester);
      }

      Future<void> end(WidgetTester tester) async {
        await close(tester);
        await tester.pump(const Duration(seconds: 40));
      }

      Future<String> stored() async => Note.fromJson(
        noteRowToServer((await db.notesDao.getNote(_tides))!),
      ).markdownContent;

      testWidgets('its text is locked, without the keyboard', (tester) async {
        final l10n = await open(tester);
        await enhance(tester);
        expect(readOnly(tester), isTrue);
        await tester.tap(find.byType(FleatherEditor));
        await settle(tester);
        expect(tester.testTextInput.isVisible, isFalse);
        expect(find.bySemanticsLabel(l10n.stopGenerating), findsOneWidget);
        await writes(tester, 'High at noon');
        expect(readOnly(tester), isFalse);
        expect(tester.testTextInput.isVisible, isFalse);
        await tester.tap(find.byType(FleatherEditor));
        await settle(tester);
        expect(tester.testTextInput.isVisible, isTrue);
        await end(tester);
      });

      testWidgets('it takes the answer, just written in or not', (
        tester,
      ) async {
        final l10n = await open(tester);
        type(tester, 11, ' sharp');
        await enhance(tester);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);

        await writes(tester, 'High at noon');
        expect(shown(tester), 'High at noon');
        expect(find.text(l10n.noteEnhanced), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(await stored(), 'High at noon');
        expect(await copies(), isEmpty);
        await end(tester);
      });

      testWidgets('words that get into it stay', (tester) async {
        final l10n = await open(tester);
        await enhance(tester);
        type(tester, 11, ' sharp');
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        await writes(tester, 'High at noon');
        expect(shown(tester), 'High at six sharp');
        expect(find.text(l10n.failedToEnhanceNote), findsOneWidget);
        expect(readOnly(tester), isFalse);
        expect(await stored(), 'High at six sharp');
        await end(tester);
      });

      testWidgets('somebody else\'s words stay, and show after it', (
        tester,
      ) async {
        final l10n = await openStored(tester);
        await enhance(tester);
        api
          ..text = 'High at six, bring rope'
          ..updatedAt += 60000000000;
        await answer(tester);
        expect(shown(tester), 'High at six');
        await writes(tester, 'High at noon');
        expect(shown(tester), 'High at six, bring rope');
        expect(find.text(l10n.failedToEnhanceNote), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(await stored(), 'High at six, bring rope');
        expect(await copies(), isEmpty);
        await end(tester);
      });

      testWidgets('a title changed elsewhere stays', (tester) async {
        await openStored(tester);
        api.written = Completer<String>();
        actions(tester).onGenerateTitle();
        await tester.pump();
        api
          ..title = 'Spring tides'
          ..updatedAt += 60000000000;
        await answer(tester);
        await writes(tester, 'Neap tides');
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        expect(find.text('Neap tides'), findsNothing);
        expect((await db.notesDao.getNote(_tides))!.title, 'Spring tides');
        await end(tester);
      });

      void showsNativeBar() {
        stubNativePlatformViews();
        PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
        PlatformUiCapabilities.debugNativeIOS26Override = true;
        addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      }

      T item<T>(WidgetTester tester, String id) => tester
              .widget<CNToolbar>(find.byType(CNToolbar))
              .items
              .singleWhere((item) => item.id == id)
          as T;

      testWidgets('iOS 26\'s bar offers Stop, and dictation has ended', (
        tester,
      ) async {
        showsNativeBar();
        final l10n = await open(tester);
        item<CNToolbarMenu>(tester, 'voice').onSelected!([0]);
        await settle(tester);
        expect(voice.run, isNotNull);
        api.written = Completer<String>();
        item<CNToolbarMenu>(tester, 'enhance').onSelected!([0]);
        await settle(tester);
        expect(voice.run, isNull);
        expect(api.enhances.single, contains('and the last words'));
        expect(readOnly(tester), isTrue);
        expect(item<CNToolbarMenu>(tester, 'voice').enabled, isFalse);

        final stop = item<CNToolbarButton>(tester, 'enhance');
        expect(stop.label, l10n.stopGenerating);
        stop.onPressed!();
        await settle(tester);
        expect(readOnly(tester), isFalse);
        expect(item<CNToolbarMenu>(tester, 'enhance').label, l10n.enhanceWithAI);
        expect(item<CNToolbarMenu>(tester, 'voice').enabled, isTrue);
        await end(tester);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('iOS 26\'s bar keeps Stop when the right to edit goes', (
        tester,
      ) async {
        showsNativeBar();
        final l10n = await openStored(tester);
        api.written = Completer<String>();
        item<CNToolbarMenu>(tester, 'enhance').onSelected!([0]);
        await settle(tester);
        api.writeAccess = false;
        await answer(tester);
        final ids = [
          for (final item in tester.widget<CNToolbar>(find.byType(CNToolbar)).items)
            item.id,
        ];
        expect(ids, contains('enhance'));
        expect(ids, isNot(contains('voice')));
        final stop = item<CNToolbarButton>(tester, 'enhance');
        expect(stop.label, l10n.stopGenerating);
        stop.onPressed!();
        await settle(tester);
        expect(
          tester
              .widget<CNToolbar>(find.byType(CNToolbar))
              .items
              .where((item) => item.id == 'enhance'),
          isEmpty,
        );
        await end(tester);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

      testWidgets('Stop stays when the right to edit goes', (tester) async {
        final l10n = await openStored(tester);
        await enhance(tester);
        api.writeAccess = false;
        await answer(tester);
        final stop = find.bySemanticsLabel(l10n.stopGenerating);
        expect(stop, findsOneWidget);
        await tester.tap(stop);
        await settle(tester);
        expect(find.byType(NoteFloatingActions), findsNothing);
        expect(readOnly(tester), isTrue);
        await writes(tester, 'High at noon');
        expect(shown(tester), 'High at six');
        expect(find.text(l10n.failedToEnhanceNote), findsNothing);
        await end(tester);
      });

      testWidgets('its files can\'t be taken out', (tester) async {
        api.text = 'High at six\n\n[tide.wav](/api/v1/files/f1/content)';
        final l10n = await open(tester);
        final remove = find.byIcon(Icons.cancel_rounded);
        expect(remove, findsOneWidget);
        await enhance(tester);
        expect(remove, findsNothing);
        await tester.tap(find.bySemanticsLabel(l10n.stopGenerating));
        await settle(tester);
        expect(remove, findsOneWidget);
        await end(tester);
      });

      testWidgets('its listed files can\'t be taken out, nor where it can only be '
          'viewed', (tester) async {
        api.files = [
          {'type': 'file', 'id': 'f1', 'name': 'tide.pdf', 'url': 'f1'},
        ];
        final l10n = await open(tester);
        final listed = find.byType(NoteFileAttachment);
        final remove = find.descendant(
          of: listed,
          matching: find.byIcon(Icons.cancel_rounded),
        );
        expect(listed, findsOneWidget);
        expect(remove, findsOneWidget);
        await enhance(tester);
        expect(remove, findsNothing);
        await tester.tap(find.bySemanticsLabel(l10n.stopGenerating));
        await settle(tester);
        expect(remove, findsOneWidget);
        await close(tester);

        api
          ..writeAccess = false
          ..updatedAt += 60000000000;
        await open(tester);
        expect(listed, findsOneWidget);
        expect(remove, findsNothing);
        await end(tester);
      });

      testWidgets('what was written just before stays until it has rested, '
          'also after Stop', (tester) async {
        final l10n = await openStored(tester);
        type(tester, 11, ' sharp');
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        await enhance(tester);
        api
          ..text = 'High at seven'
          ..updatedAt += 60000000000;
        await answer(tester);
        await tester.tap(find.bySemanticsLabel(l10n.stopGenerating));
        await settle(tester);
        expect(shown(tester), 'High at six sharp');
        await tester.pump(kNoteRest);
        await settle(tester);
        expect(shown(tester), 'High at seven');
        await end(tester);
      });

      Future<void> changesElsewhere(WidgetTester tester) async {
        api.updatedAt += 60000000000;
        await db.notesDao.mergeServerNote(
          serverRaw: await api.getNoteById(_tides),
          readerId: 'ada',
        );
        await settle(tester);
      }

      /// The note's next change waits until what this gives is completed.
      Completer<void> holdsChanges() {
        final held = Completer<void>();
        unawaited(
          container
              .read(noteLocksProvider)
              .runExclusive(_tides, () => held.future),
        );
        return held;
      }

      for (final (ended, ends) in <(String, void Function(WidgetTester))>[
        (
          'is stopped',
          (tester) => item<CNToolbarButton>(tester, 'voice').onPressed!(),
        ),
        ('has ended by itself', (_) => unawaited(voice.run!.close())),
        ('has failed', (_) => voice.run!.addError(StateError('no sound'))),
        (
          'could not begin',
          (_) => voice.beginning!.completeError(StateError('no microphone')),
        ),
      ]) {
        testWidgets('another text shows once dictation that heard nothing '
            '$ended', (tester) async {
          showsNativeBar();
          await open(tester);
          voice.lastWords = null;
          if (ended == 'could not begin') voice.beginning = Completer<void>();
          item<CNToolbarMenu>(tester, 'voice').onSelected!([0]);
          await settle(tester);
          api.text = 'High at seven';
          await changesElsewhere(tester);
          expect(shown(tester), 'High at six');
          ends(tester);
          await settle(tester);
          expect(shown(tester), 'High at seven');
          await end(tester);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }

      testWidgets('a text shown with a file\'s removal is no longer told of as '
          'in the copy', (tester) async {
        api.files = [
          {'type': 'file', 'id': 'f1', 'name': 'tide.pdf', 'url': 'f1'},
        ];
        final l10n = await open(tester);
        Future<void> writesAndRests(int at) async {
          type(tester, at, ' sharp');
          await tester.pump(const Duration(seconds: 1));
          await settle(tester);
        }

        await writesAndRests(11);
        api.text = 'High at seven';
        await changesElsewhere(tester);
        await tester.pump(kNoteRest);
        await settle(tester);
        await writesAndRests(13);
        await tester.pump(kNoteRest);
        final copy = (await db.notesDao.conflictCopyOf(_tides)).id;
        final removal = holdsChanges();
        tester
            .widget<NoteFileAttachment>(find.byType(NoteFileAttachment))
            .onDelete!();
        await settle(tester);
        await tester.tap(find.text(l10n.delete));
        await settle(tester);
        // It has the copy's words, so the same copy is filled again.
        api.text = 'High at six sharp, or at eight';
        await changesElsewhere(tester);
        expect((await db.notesDao.conflictCopyOf(_tides)).id, copy);
        expect(find.text(l10n.noteShownInCopy), findsOneWidget);
        removal.complete();
        await settle(tester);
        expect(shown(tester), 'High at six sharp, or at eight');
        expect(find.text(l10n.noteShownInCopy), findsNothing);
        await end(tester);
      });

      for (final stopsFirst in [false, true]) {
        testWidgets('another text shows once the model\'s work and a file\'s '
            'removal have ended, ${stopsFirst ? 'the work' : 'the removal'} first', (
          tester,
        ) async {
          api.files = [
            {'type': 'file', 'id': 'f1', 'name': 'tide.pdf', 'url': 'f1'},
          ];
          final l10n = await open(tester);
          final removal = holdsChanges();
          tester
              .widget<NoteFileAttachment>(find.byType(NoteFileAttachment))
              .onDelete!();
          await settle(tester);
          await tester.tap(find.text(l10n.delete));
          await settle(tester);
          await enhance(tester);
          api.text = 'High at seven';
          await changesElsewhere(tester);
          await tester.pump(kNoteRest);
          await settle(tester);

          void stop() => actions(tester).onStopEnhancing();
          if (stopsFirst) {
            stop();
            await settle(tester);
          }
          // The device can't store that the file goes.
          await db.customStatement(
            'CREATE TRIGGER full BEFORE UPDATE ON notes '
            "BEGIN SELECT RAISE(ABORT, 'full'); END",
          );
          removal.complete();
          await settle(tester);
          await db.customStatement('DROP TRIGGER full');
          if (!stopsFirst) {
            expect(shown(tester), 'High at six');
            // What says so lies over Stop.
            stop();
            await settle(tester);
          }
          expect(shown(tester), 'High at seven');
          await end(tester);
        });
      }

      for (final title in [false, true]) {
        testWidgets('closing it drops the ${title ? 'title' : 'text'}', (
          tester,
        ) async {
          await open(tester);
          api.written = Completer<String>();
          final asks = actions(tester);
          (title ? asks.onGenerateTitle : asks.onEnhance)();
          await tester.pump();
          await close(tester);
          await writes(tester, 'High at noon');
          final row = (await db.notesDao.getNote(_tides))!;
          expect(row.title, 'Tide times');
          expect(await stored(), 'High at six');
          await end(tester);
        });
      }

      for (final (what, happens) in [
        ('left', () => inView.value = false),
        (
          'of another session',
          () => container.invalidate(openWebUiAuthSessionEpochProvider),
        ),
      ]) {
        testWidgets('no model is asked about a note $what while dictation ends', (
          tester,
        ) async {
          showsNativeBar();
          await open(tester);
          item<CNToolbarMenu>(tester, 'voice').onSelected!([0]);
          await settle(tester);
          expect(voice.run, isNotNull);
          final ending = voice.ending = Completer<void>();
          api.written = Completer<String>()..complete('High at noon');
          item<CNToolbarMenu>(tester, 'enhance').onSelected!([0]);
          await tester.pump();
          happens();
          await settle(tester);
          inView.value = true;
          await settle(tester);
          ending.complete();
          await settle(tester);
          expect(api.enhances, isEmpty);
          expect(shown(tester), contains('High at six'));
          expect(shown(tester), isNot(contains('High at noon')));
          await end(tester);
        }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
      }

      for (final leaves in [false, true]) {
        testWidgets('${leaves ? 'leaving it' : 'Stop'} frees the text, and no '
            'answer comes later', (tester) async {
          final l10n = await open(tester);
          await enhance(tester);
          if (leaves) {
            inView.value = false;
          } else {
            await tester.tap(find.bySemanticsLabel(l10n.stopGenerating));
          }
          await settle(tester);
          inView.value = true;
          await settle(tester);
          expect(readOnly(tester), isFalse);
          expect(find.bySemanticsLabel(l10n.stopGenerating), findsNothing);
          await writes(tester, 'High at noon');
          expect(shown(tester), 'High at six');
          expect(find.text(l10n.noteEnhanced), findsNothing);
          expect(find.text(l10n.failedToEnhanceNote), findsNothing);
          await end(tester);
        });
      }
    });

    testWidgets('and says that it is gone also where the list of notes can\'t be '
        'read, and deletes nothing', (tester) async {
      _QuietSyncEngine.listFails = true;
      addTearDown(() => _QuietSyncEngine.listFails = false);
      final l10n = await openStored(tester);
      api.fails = _failure(status: 404, body: const {'detail': 'Not found'});
      await answer(tester);
      expect(shown(tester), 'High at six');
      expect(find.textContaining(l10n.noteNotFound), findsOneWidget);
      expect(await db.notesDao.getNote(_tides), isNotNull);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and lets go of a copy that was deleted elsewhere', (
      tester,
    ) async {
      final l10n = await openStored(tester);
      type(tester, 11, ' sharp');
      await tester.pump();
      api
        ..text = 'High at seven'
        ..updatedAt += 60000000000;
      await answer(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text(l10n.noteOpenCopy), findsOneWidget);
      final copy = (await db.notesDao.conflictCopyOf(_tides)).id!;
      await (db.delete(db.notes)..where((t) => t.id.equals(copy))).go();
      await settle(tester);
      expect(find.text(l10n.noteOpenCopy), findsNothing);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('and is not shown any more once it may not be read', (
      tester,
    ) async {
      await openStored(tester);
      api.fails = _failure(status: 403, body: const {'detail': 'Forbidden'});
      await answer(tester);
      expect(find.byType(FleatherEditor), findsNothing);
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    });
  });

  testWidgets('a note not on the device says so while its server is not '
      'reached, and opens once it is', (tester) async {
    container.read(_online.notifier).now = false;
    final l10n = await open(tester);
    expect(find.text(l10n.noteNotOnDevice), findsOneWidget);

    container.read(_online.notifier).now = true;
    await settle(tester);
    expect(shown(tester), 'High at six');
    await close(tester);
  });

  for (final (how, failure) in [
    ('offline', null),
    ('not reached', _failure(status: 502, body: 'Bad gateway')),
    ('failing', _failure(status: 500, body: const {'detail': 'Failed'})),
  ]) {
    testWidgets('a note deleted on this device is not found, its server '
        '$how', (tester) async {
      await db
          .into(db.notes)
          .insert(
            NotesCompanion.insert(
              id: _tides,
              title: 'Tide times',
              createdAt: 1,
              updatedAt: 1,
              deleted: const Value(true),
            ),
          );
      api.fails = failure;
      container.read(_online.notifier).now = failure != null;
      final l10n = await open(tester);
      expect(find.text(l10n.noteNotFound), findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('only a server that was not reached leaves it open whether the '
      'note is there', (tester) async {
    for (final (failure, reached) in [
      (_failure(), false),
      (_failure(status: 502, body: 'Bad gateway'), false),
      (_failure(status: 404, body: '404 page not found'), false),
      (_failure(status: 404, body: const {'detail': 'Not found'}), true),
    ]) {
      api.fails = failure;
      final l10n = await open(tester);
      // A dropped connection is tried again first.
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 400));
      await settle(tester);
      expect(
        find.text(reached ? l10n.noteNotFound : l10n.noteNotOnDevice),
        findsOneWidget,
        reason: '$failure',
      );
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    }
  });

  testWidgets('Open Copy leads nowhere for somebody who has gone elsewhere '
      'while it waited for a save', (tester) async {
    await open(tester);
    await close(tester);
    final router = GoRouter(
      initialLocation: Routes.notePath(_tides),
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (_, _, shell) => shell,
          branches: [
            StatefulShellBranch(
              initialLocation: Routes.notePath(_tides),
              routes: [
                GoRoute(
                  path: Routes.noteEditor,
                  builder: (_, state) => NoteEditorPage(
                    key: noteEditorKey(
                      state.pathParameters['id']!,
                      fromChat: false,
                    ),
                    noteId: state.pathParameters['id']!,
                  ),
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: Routes.chat,
                  builder: (_, _) => const Text('The chat'),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    attachRouterForTest(router);
    addTearDown(router.dispose);
    api.held = Completer<void>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await settle(tester);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(NoteEditorPage)),
    )!;
    final editor = tester
        .widget<FleatherEditor>(find.byType(FleatherEditor))
        .controller;
    void type(String text) => editor.replaceText(
      11,
      0,
      text,
      selection: const TextSelection.collapsed(offset: 11),
    );
    type(' sharp');
    await tester.pump();
    api
      ..text = 'High at seven'
      ..updatedAt += 60000000000
      ..held!.complete();
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    final saves = Completer<void>();
    unawaited(
      container.read(noteLocksProvider).runExclusive(_tides, () => saves.future),
    );
    type(' today');
    await tester.tap(find.text(l10n.noteOpenCopy));
    await settle(tester);
    router.go(Routes.chat);
    await settle(tester);
    expect(find.text('The chat'), findsOneWidget);
    saves.complete();
    await settle(tester);
    expect(find.text('The chat'), findsOneWidget);
    await close(tester);
    await tester.pump(const Duration(seconds: 10));
  });

  group('a note opened from a chat', () {
    late GoRouter router;

    /// The chat with a draft in its message box, and the note over it.
    Future<void> openOver(WidgetTester tester) async {
      router = GoRouter(
        initialLocation: Routes.chat,
        routes: [
          GoRoute(
            path: Routes.chat,
            name: RouteNames.chat,
            builder: (_, _) => const Material(child: TextField()),
            routes: [
              chatNoteRoute(
                (state, child) =>
                    MaterialPage(key: state.pageKey, child: child),
              ),
            ],
          ),
          GoRoute(
            path: Routes.noteEditor,
            name: RouteNames.noteEditor,
            builder: (_, state) =>
                NoteEditorPage(noteId: state.pathParameters['id']!),
          ),
        ],
      );
      attachRouterForTest(router);
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'And at noon?');
      openNoteFromChat(_tides);
      await tester.pumpAndSettle();
      expect(find.byType(NoteEditorPage), findsOneWidget);
    }

    void expectTheChat() {
      expect(find.byType(NoteEditorPage), findsNothing);
      expect(find.text('And at noon?'), findsOneWidget);
      expect(router.state.matchedLocation, Routes.chat);
    }

    testWidgets("leads back to it as it was, by the system's back and by the "
        "page's own", (tester) async {
      await openOver(tester);
      expect(shown(tester), 'High at six');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expectTheChat();

      openNoteFromChat(_tides);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('sidebar-page-back-button')),
      );
      await tester.pumpAndSettle();
      expectTheChat();
    });

    testWidgets('ends at the chat when there is no note to show', (
      tester,
    ) async {
      api.fails = _failure(status: 404, body: const {'detail': 'Not found'});
      await openOver(tester);
      await tester.tap(find.text('Go Back'));
      await tester.pumpAndSettle();
      expectTheChat();
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('ends at the chat when Notes is switched off', (tester) async {
      await openOver(tester);
      container.read(notesFeatureEnabledProvider.notifier).setEnabled(false);
      await tester.pumpAndSettle();
      expectTheChat();
    });
  });

  testWidgets('a note opened from the list keeps the sidebar button', (
    tester,
  ) async {
    await open(tester);
    expect(
      find.byKey(const ValueKey<String>('sidebar-page-back-button')),
      findsNothing,
    );
    await close(tester);
  });
}
