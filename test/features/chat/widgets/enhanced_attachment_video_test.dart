import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/video_attachment_cache.dart';
import 'package:conduit/features/chat/widgets/enhanced_attachment.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/features/chat/widgets/enhanced_video_attachment.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/attachments/known_files.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Answers the Files API info request with [info].
class _FileInfoApiService extends ApiService {
  _FileInfoApiService(this.info)
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final Map<String, dynamic> info;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => info;
}

/// Answers only once [answer] is through.
class _LateFileInfoApiService extends _FileInfoApiService {
  _LateFileInfoApiService(super.info);

  final answer = Completer<void>();
  bool asked = false;

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    asked = true;
    await answer.future;
    return info;
  }

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) => Completer<String>().future;
}

/// Fails any playback fetch: nothing here should load a video.
class _NoFetchVideoCache extends VideoAttachmentCache {
  @override
  Future<File> fetchForPlayback({
    required VideoDownloadClaim claim,
    required String url,
    required String cacheIdentity,
    required String extension,
    required VideoTransport Function(String url) transport,
    required bool Function() isCurrent,
    String Function(String? mediaType)? extensionForReply,
  }) => throw StateError('unexpected video fetch');
}

Future<void> _pumpAttachment(
  WidgetTester tester,
  Map<String, dynamic> info,
) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiServiceProvider.overrideWithValue(_FileInfoApiService(info)),
        videoAttachmentCacheProvider.overrideWithValue(_NoFetchVideoCache()),
      ],
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(
          body: EnhancedAttachment(attachmentId: 'file-1'),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('a Files API video declared in meta plays inline', (
    tester,
  ) async {
    await _pumpAttachment(tester, const {
      'id': 'file-1',
      'filename': 'render',
      'meta': {'content_type': 'video/mp4', 'size': 2048},
    });

    final video = tester.widget<EnhancedVideoAttachment>(
      find.byType(EnhancedVideoAttachment),
    );
    check(video.contentType).equals('video/mp4');
    check(video.sizeBytes).equals(2048);
  });

  testWidgets('a declared video type wins over an image file name', (
    tester,
  ) async {
    await _pumpAttachment(tester, const {
      'id': 'file-1',
      'filename': 'render.png',
      'meta': {'content_type': 'video/mp4'},
    });

    expect(find.byType(EnhancedImageAttachment), findsNothing);
    expect(find.byType(EnhancedVideoAttachment), findsOneWidget);
  });

  for (final (what, known, info) in <(String, KnownFile, Map<String, dynamic>)>[
    (
      'document',
      KnownFile.fileWithDetails,
      {'filename': 'tide-table.pdf', 'meta': {'size': 90000}},
    ),
    ('file with a bare name', KnownFile.file, {'filename': 'tide'}),
    (
      'picture',
      KnownFile.picture,
      {'filename': 'tide', 'meta': {'content_type': 'image/png'}},
    ),
    (
      'video',
      KnownFile.videoWithDetails,
      {'filename': 'tide', 'meta': {'content_type': 'video/mp4', 'size': 900}},
    ),
    (
      'video of unknown size',
      KnownFile.video,
      {'filename': 'tide', 'meta': {'content_type': 'video/mp4'}},
    ),
  ]) {
    for (final (state, atStart, answers) in [
      ('before the server answers', false, true),
      ('where its chat is there before what is kept was read', true, true),
      ('where the server can\'t be reached', false, false),
    ]) {
      testWidgets('a $what seen before has its room $state', (tester) async {
      final database = AppDatabase(
        DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ),
      );
      addTearDown(database.close);
      // So large that a video's words are taller than its button.
      tester.platformDispatcher.textScaleFactorTestValue =
          known == KnownFile.videoWithDetails ? 2 : 1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final api = _LateFileInfoApiService(info);
      await tester.runAsync(() => KnownFiles(database).note('file-1', known));
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          apiServiceProvider.overrideWithValue(api),
          videoAttachmentCacheProvider.overrideWithValue(_NoFetchVideoCache()),
        ],
      );
      addTearDown(container.dispose);
      Future<void> read() =>
          tester.runAsync(() => container.read(knownFilesProvider).ready);
      if (!atStart) await read();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: EnhancedAttachment(
                  attachmentId: 'file-1',
                  constraints: BoxConstraints(maxWidth: 300, maxHeight: 100),
                ),
              ),
            ),
          ),
        ),
      );
      final place = find.byType(EnhancedAttachment);
      if (atStart) {
        await read();
        await tester.pump();
      }
      final first = tester.getSize(place);
      check(api.asked).isTrue();

      if (answers) {
        api.answer.complete();
      } else {
        api.answer.completeError(StateError('offline'));
      }
      await tester.pump();
      await tester.pump();
      check(
        tester.any(find.byKey(const ValueKey('attachment-loading'))),
      ).isFalse();
      check(tester.getSize(place).height).equals(first.height);
      check(container.read(knownFilesProvider)['file-1']).equals(known);
      // What an error fades in with.
      await tester.pump(const Duration(seconds: 1));
      });
    }
  }
}
