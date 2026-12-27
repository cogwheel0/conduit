import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/widgets/file_attachment_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart'
    show uploadServerReason;
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Attached extends AttachedFilesNotifier {
  _Attached(this.file);

  final FileUploadState file;

  @override
  List<FileUploadState> build() => [file];
}

/// Records which files the card asks to upload again.
class _RecordingUploads extends MediaUploadController {
  _RecordingUploads(super.ref);

  final List<FileUploadState> retried = [];

  @override
  Future<void> retryTrayAttachment(FileUploadState file) async =>
      retried.add(file);
}

void main() {
  for (final (what, destination, forGood, offered) in [
    ('that can go later', AttachmentDestination.openWebUi, false, true),
    ('refused for good', AttachmentDestination.openWebUi, true, false),
    ('kept on this device', AttachmentDestination.device, false, false),
  ]) {
    testWidgets('a failed file $what ${offered ? 'has' : 'has no'} Retry', (
      tester,
    ) async {
      late _RecordingUploads uploads;
      final file = FileUploadState(
        file: File('/tides.txt'),
        fileName: 'tides.txt',
        fileSize: 1,
        progress: 0,
        status: FileUploadStatus.failed,
        error: 'no',
        refusedForGood: forGood,
        attachedFor: AttachedFor(destination),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            attachedFilesProvider.overrideWith(() => _Attached(file)),
            mediaUploadControllerProvider.overrideWith(
              (ref) => uploads = _RecordingUploads(ref),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: FileAttachmentWidget()),
          ),
        ),
      );
      final retry = find.bySemanticsLabel('Retry, tides.txt');
      expect(retry, offered ? findsOneWidget : findsNothing);
      if (!offered) return;
      final button = find.byKey(const ValueKey('attachment-retry-/tides.txt'));
      expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
      await tester.tap(button);
      expect(uploads.retried, [same(file)]);
    });
  }

  for (final (what, data, reason) in [
    ("a proxy's page", '<html><title>502 Bad Gateway</title></html>', null),
    ("the server's own reason", {'detail': 'Disk\n full'}, 'Disk full'),
  ]) {
    testWidgets('an upload that fails with $what says so in plain words, '
        'never as an exception', (tester) async {
      final options = RequestOptions(path: '/api/v1/files/');
      final error = DioException.badResponse(
        statusCode: 500,
        requestOptions: options,
        response: Response<Object>(
          requestOptions: options,
          statusCode: 500,
          data: data,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            attachedFilesProvider.overrideWith(
              () => _Attached(
                FileUploadState(
                  file: File('/tides.txt'),
                  fileName: 'tides.txt',
                  fileSize: 1,
                  progress: 0,
                  status: FileUploadStatus.failed,
                  error: '$error',
                  serverReason: uploadServerReason(error),
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: FileAttachmentWidget()),
          ),
        ),
      );
      expect(find.text('The file could not be uploaded.'), findsOneWidget);
      expect(find.textContaining('DioException'), findsNothing);
      expect(find.textContaining('Bad Gateway'), findsNothing);
      if (reason != null) {
        expect(tester.widget<Text>(find.text(reason)).maxLines, 2);
      }
    });
  }

  testWidgets('a long failure keeps Remove on screen and can be read to its '
      'end', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          attachedFilesProvider.overrideWith(
            () => _Attached(
              FileUploadState(
                file: File('/tides.txt'),
                fileName: 'tides.txt',
                fileSize: 1,
                progress: 0,
                status: FileUploadStatus.failed,
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery.withClampedTextScaling(
            minScaleFactor: 4,
            maxScaleFactor: 4,
            child: child!,
          ),
          home: const Scaffold(
            body: Align(
              alignment: Alignment.bottomLeft,
              child: SingleChildScrollView(
                physics: NeverScrollableScrollPhysics(),
                reverse: true,
                child: FileAttachmentWidget(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final context = tester.element(find.byType(FileAttachmentWidget));
    final remove = find.bySemanticsLabel(
      MaterialLocalizations.of(context).deleteButtonTooltip,
    );
    expect(remove.hitTestable(), findsOneWidget);

    final text = find.text('The file could not be uploaded.');
    final before = tester.getBottomLeft(text).dy;
    await tester.drag(
      find
          .ancestor(of: text, matching: find.byType(SingleChildScrollView))
          .first,
      const Offset(0, -80),
    );
    await tester.pump();
    expect(tester.getBottomLeft(text).dy, lessThan(before));
  });
}
