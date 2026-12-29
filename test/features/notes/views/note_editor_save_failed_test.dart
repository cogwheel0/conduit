import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart' show noteLocksProvider;
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _tides = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

class _QuietSyncEngine extends SyncEngine {
  @override
  Future<void> sendRestingNotes() async {}

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  /// What a pull finds out.
  Future<void> Function()? finds;

  @override
  Future<void> reconcileNow() async => finds?.call();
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

  /// Whose the note is, whether it may be edited, and whether it is reached.
  String owner = 'ada';
  bool write = true;
  bool reached = true;

  /// Whether the account may not even read it any more.
  bool forbidden = false;

  /// While set, a read of the note waits for it.
  Completer<void>? holds;

  String text = 'High at six';
  int updatedAt = 1713786305000000000;

  /// The names of the recordings sent. None is ever taken: it waits.
  final sent = <String>{};

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    sent.add(fileName);
    throw DioException(requestOptions: RequestOptions(path: '/'));
  }

  /// The note's pages, where it has several.
  List<Map<String, dynamic>>? pages;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    await holds?.future;
    if (!reached) {
      throw DioException(requestOptions: RequestOptions(path: '/$id'));
    }
    if (forbidden) {
      final options = RequestOptions(path: '/$id');
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: options, statusCode: 403),
      );
    }
    return {
      'id': id,
      'user_id': owner,
      'title': 'Tide times',
      'write_access': write,
      'data': {
        'content': {'md': text, 'html': '', 'json': null},
        'pages': ?pages,
      },
      'meta': <String, dynamic>{},
      'access_grants': <Map<String, dynamic>>[],
      'created_at': 1713786305000000000,
      'updated_at': updatedAt,
    };
  }
}

void main() {
  late AppDatabase db;
  late _Notes api;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _Notes();
    addTearDown(api.dispose);
    container = ProviderContainer(
      retry: (_, _) => null,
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
        isOnlineProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
        syncEngineProvider.overrideWith(_QuietSyncEngine.new),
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

  Future<AppLocalizations> open(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NoteEditorPage(noteId: _tides),
        ),
      ),
    );
    await settle(tester);
    return AppLocalizations.of(tester.element(find.byType(NoteEditorPage)))!;
  }

  String shown(WidgetTester tester) => tester
      .widget<FleatherEditor>(find.byType(FleatherEditor))
      .controller
      .document
      .toPlainText()
      .trim();

  testWidgets('a save that failed says so in words, and the text stays', (
    tester,
  ) async {
    final l10n = await open(tester);
    await db.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON notes '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    tester
        .widget<FleatherEditor>(find.byType(FleatherEditor))
        .controller
        .replaceText(0, 0, 'Low at noon. ');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    expect(find.text(l10n.noteSaveFailed), findsOneWidget);
    expect(find.textContaining('disk full'), findsNothing);
    expect(shown(tester), 'Low at noon. High at six');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  Future<void> pull(WidgetTester tester) async {
    unawaited(
      tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator))
          .onRefresh(),
    );
    await settle(tester);
  }

  group('words stored before the right to edit went', () {
    const own = ValueKey<String>('note-save-as-own');
    const discard = ValueKey<String>('note-discard-draft');

    /// The editor with them, stored but never sent, and with [typedOn] typed
    /// as the right goes, too late to be stored.
    Future<AppLocalizations> write(
      WidgetTester tester, {
      String typedOn = '',
      bool opens = true,
    }) async {
      api.owner = 'rae';
      final l10n = opens
          ? await open(tester)
          : AppLocalizations.of(tester.element(find.byType(NoteEditorPage)))!;
      tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, 'Low at noon. ');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect((await db.notesDao.getNote(_tides))!.dirtyData, isTrue);
      expect(find.byKey(own), findsNothing);
      if (typedOn.isNotEmpty) {
        tester
            .widget<FleatherEditor>(find.byType(FleatherEditor))
            .controller
            .replaceText(0, 0, typedOn);
        await tester.pump(const Duration(milliseconds: 100));
      }
      api.write = false;
      await db.notesDao.storeNoteAccessProjection(_tides, writeAccess: false);
      await settle(tester);
      return l10n;
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    }

    /// The shared note is still here, as its server has it, and the only other
    /// one is the user's own.
    Future<void> expectBoth() async {
      final (shared, own) = switch (await db.select(db.notes).get()) {
        [final a, final b] when a.id == _tides => (a, b),
        [final a, final b] => (b, a),
        final rows => throw TestFailure('${rows.length} notes'),
      };
      expect(own.id, startsWith('local:'));
      expect(shared.id, _tides);
      expect(shared.dirtyData || shared.dirtyTitle, isFalse);
      expect(shared.data, isNot(contains('Low at noon')));
    }

    testWidgets('are offered at once, and again as the note is opened', (
      tester,
    ) async {
      final l10n = await write(tester);
      for (var opening = 0; opening < 2; opening++) {
        expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
        expect(find.byKey(own), findsOneWidget);
        expect(shown(tester), 'Low at noon. High at six');
        await close(tester);
        await open(tester);
      }
      // The right comes back, as a sync finds out: they are the note's again.
      api.write = true;
      await db.notesDao.mergeServerNote(
        serverRaw: await api.getNoteById(_tides),
        readerId: 'ada',
      );
      await settle(tester);
      expect(find.byKey(own), findsNothing);
      expect(shown(tester), 'Low at noon. High at six');
      expect(
        tester.widget<FleatherEditor>(find.byType(FleatherEditor)).readOnly,
        isFalse,
      );
      await close(tester);
    });

    // The sidebar opening over the note takes the focus from its text.
    for (final (name, happens) in [
      (
        'the text loses the focus',
        (WidgetTester tester) async {
          FocusManager.instance.primaryFocus?.unfocus();
          await settle(tester);
        },
      ),
      ('the note is pulled down', pull),
    ]) {
      testWidgets('stay offered as $name', (tester) async {
        api.owner = 'rae';
        final l10n = await open(tester);
        await tester.tap(find.byType(FleatherEditor));
        await tester.pump();
        await write(tester);
        expect(find.byKey(own), findsOneWidget);

        await happens(tester);
        expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
        expect(find.byKey(discard), findsOneWidget);
        expect(shown(tester), 'Low at noon. High at six');
        await tester.tap(find.byKey(own));
        await settle(tester);
        await expectBoth();
        expect(shown(tester), 'Low at noon. High at six');
        await close(tester);
      });
    }

    for (final typedOn in ['', 'Wind. ']) {
      testWidgets('go into a note of the user\'s own, and out of the shared one'
          '${typedOn.isEmpty ? '' : ', with what was typed right before'}', (
        tester,
      ) async {
        await write(tester, typedOn: typedOn);
        await tester.tap(find.byKey(own));
        await settle(tester);
        expect(find.byKey(own), findsNothing);
        expect(shown(tester), '${typedOn}Low at noon. High at six');
        await expectBoth();
        await close(tester);
      });
    }

    testWidgets('and what was typed right before it went, which nothing had '
        'stored, are the note\'s again once the right is back', (tester) async {
      final l10n = await write(tester, typedOn: 'Wind. ');
      expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);
      expect(shown(tester), 'Wind. Low at noon. High at six');

      api.write = true;
      await db.notesDao.mergeServerNote(
        serverRaw: await api.getNoteById(_tides),
        readerId: 'ada',
      );
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(shown(tester), 'Wind. Low at noon. High at six');
      expect(find.byKey(own), findsNothing);
      final row = (await db.notesDao.getNote(_tides))!;
      expect(
        Note.fromJson(noteRowToServer(row)).markdownContent.trim(),
        'Wind. Low at noon. High at six',
      );
      await close(tester);
    });

    testWidgets('are given up with what was typed right before it went', (
      tester,
    ) async {
      await write(tester, typedOn: 'Wind. ');
      await tester.tap(find.byKey(discard));
      await settle(tester);
      await settle(tester);
      expect(shown(tester), 'High at six');
      expect(find.byKey(discard), findsNothing);
      await close(tester);
    });

    testWidgets('are gone once given up in a note that can\'t be read any '
        'more', (tester) async {
      final l10n = await write(tester);
      api.forbidden = true;
      await tester.tap(find.byKey(discard));
      await settle(tester);
      await settle(tester);
      expect(find.textContaining('Low at noon'), findsNothing);
      expect(find.text(l10n.noteNotFound), findsOneWidget);
      expect(await db.notesDao.getNote(_tides), isNull);
      await close(tester);
    });

    Future<void> merge() async => db.notesDao.mergeServerNote(
      serverRaw: await api.getNoteById(_tides),
      readerId: 'ada',
    );

    testWidgets('and typed on are the note\'s again once the right is back, '
        'though a newer text there took the stored ones\' place before', (
      tester,
    ) async {
      final l10n = await write(tester, typedOn: 'Wind. ');
      api
        ..text = 'High at seven'
        ..updatedAt += 1000000000;
      await merge();
      await settle(tester);
      expect((await db.notesDao.getNote(_tides))!.dirtyData, isFalse);
      expect(find.text(l10n.noteAccessRevokedNotice), findsOneWidget);

      api.write = true;
      await merge();
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text(l10n.noteAccessRevokedNotice), findsNothing);
      expect(
        tester.widget<FleatherEditor>(find.byType(FleatherEditor)).readOnly,
        isFalse,
      );
      expect(shown(tester), 'Wind. Low at noon. High at six');
      await close(tester);
    });

    for (final (choice, button) in [('given up', discard), ('kept', own)]) {
      testWidgets('don\'t go to the shared note when the right comes back as '
          'they are being $choice', (tester) async {
        await write(tester, typedOn: 'Wind. ');
        final held = choice == 'given up' ? Completer<void>() : null;
        api.holds = held;
        await tester.tap(find.byKey(button));
        await tester.pump();
        api
          ..holds = null
          ..write = true;
        if (held == null) {
          unawaited(merge());
        } else {
          await merge();
          await settle(tester);
          held.complete();
        }
        await settle(tester);
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
        final row = await db.notesDao.getNote(_tides);
        expect(row?.dirtyData ?? false, isFalse);
        expect(row?.data ?? '', isNot(contains('noon')));
        expect(await db.outboxDao.activeForChat(_tides), isEmpty);
        expect(
          shown(tester),
          held == null ? 'Wind. Low at noon. High at six' : 'High at six',
        );
        await close(tester);
      });
    }

    testWidgets('go into a note of the user\'s own, but not what another '
        'editor has stored since', (tester) async {
      await write(tester);
      final row = (await db.notesDao.getNote(_tides))!;
      await (db.update(db.notes)..where((t) => t.id.equals(_tides))).write(
        NotesCompanion(
          data: Value(row.data.replaceAll('Low at noon.', 'Low at one.')),
        ),
      );
      await settle(tester);
      await tester.tap(find.byKey(own));
      await settle(tester);
      expect(shown(tester), 'Low at noon. High at six');
      final left = await db.notesDao.getNote(_tides);
      expect(left?.dirtyData, isTrue);
      expect(left?.data, contains('Low at one.'));
      await close(tester);
    });

    testWidgets('are taken out of the page they were written on', (
      tester,
    ) async {
      Map<String, dynamic> page(String id, String text) => {
        'id': id,
        'title': id,
        'content': {'md': text, 'html': '', 'json': null},
        'revision': 1,
      };
      api
        ..owner = 'rae'
        ..pages = [page('main', 'High at six'), page('p2', 'Buoys')]
        ..text = '## main\n\nHigh at six\n\n## p2\n\nBuoys';
      await open(tester);
      await tester.tap(find.byKey(const ValueKey<String>('note-page-chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('note-page-p2')));
      await tester.pumpAndSettle();
      await write(tester, opens: false);
      expect(shown(tester), 'Low at noon. Buoys');
      // A sync has the note just then.
      final syncing = Completer<void>();
      unawaited(
        container
            .read(noteLocksProvider)
            .runExclusive(_tides, () => syncing.future),
      );
      await tester.tap(find.byKey(own));
      await settle(tester);
      // Made and taken out as one, with no sync in between.
      expect((await db.select(db.notes).get()).map((row) => row.id), [_tides]);
      syncing.complete();
      await settle(tester);
      expect(shown(tester), 'Low at noon. Buoys');
      await expectBoth();
      await close(tester);
    });

    for (final forbidden in [false, true]) {
    testWidgets('are given up on the page shown, and stay offered on the '
        'other${forbidden ? ', in a note that can\'t be read any more' : ''}',
        (tester) async {
      Map<String, dynamic> page(String id, String text) => {
        'id': id,
        'title': id,
        'content': {'md': text, 'html': '', 'json': null},
        'revision': 1,
      };
      Future<void> go(String id) async {
        await tester.tap(find.byKey(const ValueKey<String>('note-page-chip')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey<String>('note-page-$id')));
        await tester.pumpAndSettle();
      }

      void type(String text) => tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, text);

      api
        ..owner = 'rae'
        ..pages = [page('main', 'High at six'), page('p2', 'Buoys')]
        ..text = '## main\n\nHigh at six\n\n## p2\n\nBuoys';
      await open(tester);
      type('Wind. ');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      await go('p2');
      await write(tester, opens: false);
      expect(shown(tester), 'Low at noon. Buoys');

      api.forbidden = forbidden;
      await tester.tap(find.byKey(discard));
      await tester.pumpAndSettle();
      if (forbidden) {
        await go('main');
        expect(shown(tester), 'Wind. High at six');
        expect(find.byKey(discard), findsOneWidget);
        await go('p2');
        expect(shown(tester), isEmpty);
        expect(find.byKey(discard), findsNothing);
        return close(tester);
      }
      expect(shown(tester), 'Buoys');
      expect(find.byKey(discard), findsNothing);
      await go('main');
      expect(shown(tester), 'Wind. High at six');
      expect(find.byKey(discard), findsOneWidget);
      await go('p2');
      expect(find.byKey(discard), findsNothing);
      await go('main');
      await tester.tap(find.byKey(discard));
      await tester.pumpAndSettle();
      expect(shown(tester), 'High at six');
      expect(find.byKey(discard), findsNothing);
      expect((await db.notesDao.getNote(_tides))!.dirtyData, isFalse);
      await close(tester);
    });
    }

    testWidgets('leave what was recorded on another page with the shared note', (
      tester,
    ) async {
      Map<String, dynamic> page(String id, String text) => {
        'id': id,
        'title': id,
        'content': {'md': text, 'html': '', 'json': null},
        'revision': 1,
      };
      api.pages = [page('main', 'High at six'), page('p2', 'Buoys')];
      await write(tester);
      final folder = Directory.systemTemp.createTempSync('note-editor');
      addTearDown(() => folder.deleteSync(recursive: true));
      final recordings = NoteAudioUploadStore(
        applicationSupportDirectory: () async => folder,
        temporaryDirectory: () async => folder,
      );
      // The page makes its own store, in the app's folders.
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(paths, (_) async => folder.path);
      addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
      await tester.runAsync(() async {
        for (final page in ['main', 'p2']) {
          final file = await File('${folder.path}/$page.m4a').writeAsBytes([1]);
          await recordings.stage(
            source: file,
            serverId: 'harbour',
            accountId: noteAudioAccountId('ada')!,
            noteId: _tides,
            fileName: '$page.m4a',
            pageId: page,
          );
        }
      });
      // Read from the files: the store waits for work of the test's own time.
      Map<Object?, bool> withShared() => {
        for (final file in folder.listSync(recursive: true).whereType<File>())
          if (file.path.endsWith('manifest.json'))
            if (jsonDecode(file.readAsStringSync()) case final Map item)
              item['fileName']: item['noteId'] == _tides,
      };
      expect(withShared(), {'main.m4a': true, 'p2.m4a': true});
      await tester.tap(find.byKey(own));
      // Sent on once it is moved. Its folder can't be read before: it goes from
      // one note's to the other's in one step.
      while (!api.sent.contains('main.m4a')) {
        // Each file access ends outside of the test's own time.
        await tester.runAsync(pumpEventQueue);
        await tester.pump();
      }
      expect(find.byKey(own), findsNothing);
      expect(withShared(), {'main.m4a': false, 'p2.m4a': true});
      await close(tester);
    });

    testWidgets('are given up only once the server can be asked', (
      tester,
    ) async {
      final l10n = await write(tester);
      api.reached = false;
      await tester.tap(find.byKey(discard));
      await settle(tester);
      expect(find.text(l10n.errorMessage), findsOneWidget);
      expect(shown(tester), 'Low at noon. High at six');

      api.reached = true;
      await tester.pump(const Duration(seconds: 10));
      await tester.tap(find.byKey(discard));
      await settle(tester);
      await settle(tester);
      expect(shown(tester), 'High at six');
      expect(find.byKey(discard), findsNothing);
      expect((await db.notesDao.getNote(_tides))!.dirtyData, isFalse);
      await close(tester);
    });
  });

  testWidgets('a note opened to read can be edited once the right to is '
      'there', (tester) async {
    bool readOnly() =>
        tester.widget<FleatherEditor>(find.byType(FleatherEditor)).readOnly;
    api
      ..owner = 'rae'
      ..write = false;
    await open(tester);
    expect(readOnly(), isTrue);
    api.write = true;
    await db.notesDao.mergeServerNote(
      serverRaw: await api.getNoteById(_tides),
      readerId: 'ada',
    );
    await settle(tester);
    expect(readOnly(), isFalse);
    expect(shown(tester), 'High at six');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  for (final written in ['saved', 'being typed', 'typed after it']) {
    testWidgets('a note deleted elsewhere while it is open goes on in the note '
        'that is left of it, which is said, its words $written', (
      tester,
    ) async {
      final l10n = await open(tester);
      void type(String text) => tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, text);
      Future<void> save() async {
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
      }

      if (written != 'typed after it') {
        type('Low at noon. ');
        await save();
      }
      if (written == 'being typed') type('Wind. ');
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      final gone = find.text(
        '${l10n.noteNotFound}\n${l10n.noteMissingMessage}',
      );
      if (written == 'typed after it') {
        await settle(tester);
        expect(gone, findsOneWidget);
        expect(shown(tester), 'High at six');
        type('Low at noon. ');
      }
      await save();

      expect(find.text(l10n.noteRecovered), findsOneWidget);
      expect(gone, findsNothing);
      type('Fog. ');
      await save();
      final row = await db.select(db.notes).getSingle();
      expect(row.id, startsWith('local:'));
      expect(
        shown(tester),
        'Fog. ${written == 'being typed' ? 'Wind. ' : ''}'
        'Low at noon. High at six',
      );
      expect(
        Note.fromJson(noteRowToServer(row)).markdownContent.trim(),
        shown(tester),
      );
      expect(find.text(row.title), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  testWidgets('a note that is listed again under its id is gone no more', (
    tester,
  ) async {
    final l10n = await open(tester);
    await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
    await settle(tester);
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);

    await db.notesDao.mergeServerNote(
      serverRaw: await api.getNoteById(_tides),
      readerId: 'ada',
    );
    await pull(tester);
    expect(find.textContaining(l10n.noteMissingMessage), findsNothing);
    expect(shown(tester), 'High at six');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a note that is gone still says so on another of its pages', (
    tester,
  ) async {
    Map<String, dynamic> page(String id, String text) => {
      'id': id,
      'title': id,
      'content': {'md': text, 'html': '', 'json': null},
    };
    api.pages = [page('main', 'High at six'), page('p2', 'Low at noon')];
    final l10n = await open(tester);
    await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
    await settle(tester);
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('note-page-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('note-page-p2')));
    await tester.pumpAndSettle();
    expect(shown(tester), 'Low at noon');
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a pull that finds the open note gone shows that in its place, '
      'also when the page is told first', (tester) async {
    final l10n = await open(tester);
    final engine =
        container.read(syncEngineProvider.notifier) as _QuietSyncEngine;
    engine.finds = () async {
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    };
    await pull(tester);
    expect(find.text(l10n.noteNotFound), findsOneWidget);
    expect(find.byType(FleatherEditor), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  for (final left in [false, true])
    testWidgets('that a note was deleted elsewhere is said on the iPhone once '
        'Settings has closed${left ? ', but not to the next account' : ''}', (
      tester,
    ) async {
      final l10n = await open(tester);
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final bridge = NativeSheetBridge.instance..debugSettingsSheetOpen = true;
      addTearDown(() => bridge.debugSettingsSheetOpen = false);
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, 'Low at noon. ');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(shown(tester), 'Low at noon. High at six');
      expect(find.text(l10n.noteRecovered), findsNothing);

      if (left) container.invalidate(openWebUiAuthSessionEpochProvider);
      bridge.onDismissed();
      await tester.pump();
      expect(
        find.text(l10n.noteRecovered),
        left ? findsNothing : findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });

  testWidgets('a new title alone brings no note back that was deleted '
      'elsewhere, and goes with what is written in it after', (tester) async {
    final l10n = await open(tester);
    await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
    await tester.enterText(find.byType(TextField).first, 'Tide table');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    expect(await db.select(db.notes).get(), isEmpty);
    expect(find.text('Tide table'), findsOneWidget);
    expect(shown(tester), 'High at six');
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);
    // Pulled down once more, it is still there to read.
    await pull(tester);
    expect(find.text('Tide table'), findsOneWidget);
    expect(shown(tester), 'High at six');
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);
    // Nothing is left to save, which would hold the page open.
    expect(
      tester.widgetList<PopScope>(find.byType(PopScope)).map((it) => it.canPop),
      isNot(contains(false)),
    );

    tester
        .widget<FleatherEditor>(find.byType(FleatherEditor))
        .controller
        .replaceText(0, 0, 'Low at noon. ');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(find.text(l10n.noteRecovered), findsOneWidget);
    final row = await db.select(db.notes).getSingle();
    expect(row.title, 'Tide table');
    expect(
      Note.fromJson(noteRowToServer(row)).markdownContent.trim(),
      'Low at noon. High at six',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}
