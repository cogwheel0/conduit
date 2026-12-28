import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/services/local_document_extraction_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final shared = jsonDecode(
    File(
      'packages/conduit_core/test/fixtures/transcript/'
      'file_refusals.json',
    ).readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final raw in shared['cases'] as List<dynamic>) {
    final wanted = raw as Map<String, dynamic>;
    test('the core shared case: ${wanted['name']}', () {
      final refusal = FileRefusal(
        FileRefusalReason.values.byName(wanted['reason'] as String),
        name: wanted['file'] as String?,
        limit: wanted['limit'] as int?,
      );
      expect(
        fileRefusalText(AppLocalizationsEn(), refusal),
        wanted['expected'],
      );
    });
  }

  for (final code in LocalDocumentExtractionError.values) {
    test('a document refused as ${code.name} is said without a path or the '
        'exception', () {
      final error = LocalDocumentExtractionException(
        code: code,
        documentName: sanitizeLocalDocumentFilename(
          '/private/var/mobile/tides.txt',
        ),
        limit: 8 * 1024 * 1024,
      );
      final said = fileRefusalText(AppLocalizationsEn(), fileRefusalOf(error)!);
      expect(said, isNot(anyOf(contains('/'), contains('Exception'))));
      expect(said, isNot(contains(code.name)));
    });
  }

  test('a failed file says its reason, or that it was not uploaded where the '
      'app has no words of its own', () {
    final l10n = lookupAppLocalizations(const Locale('de'));
    String said(String? error, [FileRefusal? refusal, String? server]) =>
        failedFileText(
          l10n,
          FileUploadState(
            file: File('/tides.txt'),
            fileName: 'tides.txt',
            fileSize: 1,
            progress: 0,
            status: FileUploadStatus.failed,
            error: error,
            refusal: refusal,
            serverReason: server,
          ),
        );
    expect(said(kHttpsOnlyError), l10n.serverTakesFilesHttpsOnly);
    expect(said(kLibreChatHttpsOnlyError), l10n.answerErrorLibreChatHttpsOnly);
    expect(
      said('kept', const FileRefusal(FileRefusalReason.pdfNotTaken)),
      l10n.fileRefusalPdfNotTaken,
    );
    // Its name is beside it.
    expect(
      said(
        'kept',
        const FileRefusal(
          FileRefusalReason.fileTooLarge,
          name: 'tides.txt',
          limit: 8,
        ),
      ),
      fileRefusalText(
        l10n,
        const FileRefusal(FileRefusalReason.fileTooLarge, limit: 8),
      ),
    );
    expect(
      said(
        const AttachmentRouteRefusedException(
          ChatSendRefusal.directChatOtherModel,
        ).toString(),
      ),
      l10n.chatStaysOnDeviceNeedsDirectModel,
    );
    expect(
      said(
        const DirectChatInputException(kDirectModelUnavailableMessage)
            .toString(),
      ),
      l10n.chatBackendModelUnavailable,
    );
    expect(
      said(kHermesFilesOnlyInHermesChatsMessage),
      l10n.hermesFilesOnlyInHermesChats,
    );
    for (final unsure in [
      kUploadOutcomeUnknownError,
      // As an earlier version stored it.
      'Upload outcome is indeterminate; automatic retry disabled: '
          'DioException [connection error]: null',
      'Upload was interrupted after it started; automatic retry is disabled '
          'because the server outcome is unknown.',
    ]) {
      expect(said(unsure), l10n.fileMayHaveArrived);
    }
    final sentence = l10n.workspaceKnowledgeUploadFailed;
    expect(said('StateError: tides'), sentence);
    expect(said(null), sentence);
    expect(said('kept', null, 'Disk full'), '$sentence\nDisk full');
    // One the app has words for keeps them alone.
    expect(
      said(kHttpsOnlyError, null, 'Disk full'),
      l10n.serverTakesFilesHttpsOnly,
    );
  });
}
