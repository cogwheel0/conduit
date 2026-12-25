import 'dart:io';

import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/widgets/file_attachment_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/services/media_upload.dart'
    show kTemporaryChatNotAllowedMessage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Attached extends AttachedFilesNotifier {
  _Attached(this.file);

  final FileUploadState file;

  @override
  List<FileUploadState> build() => [file];
}

void main() {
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
                error: 'The tide table is too long. ' * 60,
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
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

    final text = find.textContaining('The tide table');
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

  testWidgets('only a file refused with its temporary chat offers Retry, and '
      'says why', (tester) async {
    for (final (error, offered) in [
      (kTemporaryChatNotAllowedMessage, true),
      ('No route to the server.', false),
    ]) {
      await tester.pumpWidget(
        ProviderScope(
          key: ValueKey(error),
          overrides: [
            attachedFilesProvider.overrideWith(
              () => _Attached(
                FileUploadState(
                  file: File('/tides.txt'),
                  fileName: 'tides.txt',
                  fileSize: 1,
                  progress: 0,
                  status: FileUploadStatus.failed,
                  error: error,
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
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(FileAttachmentWidget)),
      )!;
      expect(
        find.text(l10n.temporaryChatNotAllowed),
        offered ? findsOneWidget : findsNothing,
      );
      expect(
        find.byTooltip(l10n.retry),
        offered ? findsOneWidget : findsNothing,
      );
    }
  });
}
