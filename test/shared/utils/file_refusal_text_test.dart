import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/local_document_extraction_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final reason in FileRefusalReason.values) {
    test('${reason.name} has a sentence in every language', () {
      final refusal = FileRefusal(reason, name: 'tides.txt', limit: 4);
      final english = fileRefusalText(AppLocalizationsEn(), refusal);
      // The text kept where there is no room for a code is the same one.
      expect(fileRefusalStoredText(refusal), english);
      for (final locale in AppLocalizations.supportedLocales) {
        final said = fileRefusalText(lookupAppLocalizations(locale), refusal);
        expect(said.trim(), isNotEmpty);
        expect(said, isNot(contains('null')));
        if (locale.languageCode != 'en') expect(said, isNot(english));
      }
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

  test('a limit in bytes is said in megabytes', () {
    final refusal = FileRefusal.over(
      FileRefusalReason.fileTooLarge,
      8 * 1024 * 1024,
      name: 'tides.txt',
    );
    expect(refusal.limit, 8);
  });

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
