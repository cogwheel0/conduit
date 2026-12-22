import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/local_document_extraction_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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

  test('a file with no name is still said', () {
    final l10n = AppLocalizationsEn();
    expect(
      fileRefusalText(
        l10n,
        const FileRefusal(FileRefusalReason.fileUnreadable),
      ),
      l10n.fileRefusalFileUnreadable(l10n.attachmentLabel),
    );
  });
}
